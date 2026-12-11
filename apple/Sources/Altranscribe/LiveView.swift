import SwiftUI
import AltranscribeCore

struct LiveView: View {
    @Bindable var model: AppModel
    @AppStorage("showInspector") private var showInspector = true

    var body: some View {
        LiveSession(model: model)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A plain inset: `safeAreaBar` lightens the strip its bar stands on, a band across the page that
        // the transcript's fade under the bar makes unnecessary. What keeps a session from starting is said
        // just above the button it disables.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                LiveBlocker(model: model)
                TransportBar(model: model)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .navigationTitle(L("Live"))
        .toolbar {
            ToolbarItem {
                Toggle(isOn: $model.captionsVisible) { Label(L("Captions"), systemImage: "captions.bubble") }
                    .toggleStyle(.button)
                    .help(L(model.captionsVisible ? "Hide Captions" : "Show Captions") + " ⇧⌘C")
            }
            ToolbarSpacer(.fixed)
            InspectorToggle(isPresented: $showInspector)
        }
    }
}

/// The notice above the live page's bar, while nothing is being captured.
private struct LiveBlocker: View {
    let model: AppModel
    var body: some View {
        ZStack {
            if !model.busy, let blocker = model.blocker(live: true) {
                BlockerNotice(blocker: blocker, model: model).transition(.rise)
            }
        }
        // While nothing is captured the line is kept, so the page above does not move when a notice comes or goes.
        .frame(minHeight: model.busy ? 0 : 16)
        .animation(Motion.content, value: model.busy ? nil : model.blocker(live: true))
    }
}

/// The live page's content: the welcome page, or the session's transcript. The transcript changes with
/// every word that is recognized; reading it here keeps those changes away from the page's bar, title
/// and toolbar, which would otherwise be worked out again each time.
private struct LiveSession: View {
    let model: AppModel

    /// The session on screen: the one being captured, or the last one until a new session starts.
    private var record: TranscriptRecord? {
        guard model.phase != .preparing || model.queueRunning,
              let record = model.activeRecord, record.source != .file else { return nil }
        return record
    }
    private var live: LiveState? {
        switch model.phase {
        case .recording: .recording
        case .paused: .paused
        case .finishing: .finishing
        default: nil
        }
    }

    var body: some View {
        // A new session blurs the welcome page into its transcript; starting another blurs it back.
        ZStack {
            if let record {
                TranscriptScroll(record: record, live: live) { record in
                    RecordHeader(model: model, record: record, compact: true)
                }
                .transition(.page)
            } else {
                LiveWelcome(model: model).transition(.page)
            }
        }
        .animation(Motion.content, value: record?.id)
    }
}

/// What the live page shows before the first session: the source, and nothing else. The options are in the
/// inspector, and the bar holds the source and the Start button.
private struct LiveWelcome: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            HeroSymbol(name: model.source.heroSymbol, active: model.phase == .preparing)
                // Sits a little above the middle, where the eye expects it.
                .padding(.top, 40)
                .padding(.bottom, 88)
                .frame(maxWidth: .infinity)
        }
        // Content shorter than the page sits in the middle; taller content scrolls from the top.
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .fadesUnderBars()
        .animation(Motion.content, value: model.source)
    }
}

/// A bottom accessory bar. The system owns the controls' materials and interaction effects.
struct TransportBar: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmDiscard = false
    @State private var acknowledgedSave: Date?

    private var acknowledgingSave: Bool {
        guard stage == .idle, let saved = model.sessionSavedAt, saved != acknowledgedSave else { return false }
        return Date.now.timeIntervalSince(saved) < Motion.acknowledgement
    }

    private enum Stage { case idle, preparing, capturing, finishing }
    private var stage: Stage {
        if model.queueRunning || model.isPostProcessing { return .idle }
        switch model.phase {
        case .preparing: return .preparing
        case .recording, .paused: return .capturing
        case .finishing: return .finishing
        case .idle, .files: return .idle
        }
    }

    var body: some View {
        // Status at the leading edge and actions at the trailing edge; one above the other where the
        // column is narrow. Nothing here reads the transcript, the clock or the input level, which change
        // many times a second while recording: the views that show them do.
        BarLayout {
            HStack(spacing: 0) { status }
            HStack(spacing: 0) { actions }
        }
        .controlSize(.large)
        // The bar floats over content in the control layer, so its controls are Liquid Glass.
        .buttonStyle(.glass)
        .task(id: model.sessionSavedAt) {
            guard let saved = model.sessionSavedAt else { return }
            let remaining = Motion.acknowledgement - Date.now.timeIntervalSince(saved)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { acknowledgedSave = saved }
        }
        .confirmationDialog(L("Discard this recording?"), isPresented: $confirmDiscard) {
            Button(L("Discard"), role: .destructive) { model.cancel(discardRecording: true) }
        } message: { DiscardMessage(model: model) }
    }

    @ViewBuilder private var status: some View {
        switch stage {
        case .idle:
            if acknowledgingSave {
                Label(L("Saved"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                AudioSourcePicker(selection: $model.source).fixedSize()
                    .disabled(model.busy)
            }
        case .preparing, .finishing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.status.text).foregroundStyle(.secondary)
            }
        case .capturing:
            HStack(spacing: 12) {
                // Recording pulses red; pausing turns it a steady orange, so the state reads without words.
                PulsingDot(color: model.phase == .paused ? .systemOrange : .systemRed, pulsing: model.phase == .recording)
                    // On the digits' optical middle rather than the line's.
                    .offset(y: -1)
                SessionClock(model: model)
                LevelMeter(model: model)
                PendingTranslations(model: model)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        switch stage {
        case .idle:
            HStack(spacing: 12) {
                if model.source == .microphone {
                    MicrophonePicker(selection: $model.settings.microphoneDeviceUID)
                        .disabled(model.busy)
                        .transition(.opacity)
                }
                Button(L("Start"), systemImage: "record.circle.fill") { model.startLive() }
                    .buttonStyle(.glassProminent)
                    .tint(.red)
                    .disabled(model.busy || !model.canStart(live: true))
                    .help(L("Start Transcription") + " ⇧⌘R")
                    // In a narrow column the microphone's name gives way before the button's title does.
                    .layoutPriority(1)
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.1) : Motion.quick, value: model.source)
        case .preparing, .finishing:
            Button(L("Cancel")) { model.cancel() }
        case .capturing:
            HStack(spacing: 8) {
                // Glass circles like the bar's other controls.
                Button { model.togglePause() } label: {
                    Label(model.phase == .paused ? L("Resume") : L("Pause"),
                          systemImage: model.phase == .paused ? "play.fill" : "pause.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
                .help((model.phase == .paused ? L("Resume") : L("Pause")) + " ⇧⌘P")
                Menu {
                    Button(L("Discard Recording…"), systemImage: "trash", role: .destructive) { confirmDiscard = true }
                } label: { Label(L("More"), systemImage: "ellipsis").labelStyle(.iconOnly) }
                .menuStyle(.button)
                .buttonBorderShape(.circle)
                .menuIndicator(.hidden)
                .help(L("More"))
                Button(L("Stop"), systemImage: "stop.fill") { model.stopAndSave() }
                    .buttonStyle(.glassProminent)
                    .help(L("Stop and Save") + " ⇧⌘S")
            }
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
