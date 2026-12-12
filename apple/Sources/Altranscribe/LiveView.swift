import SwiftUI
import AltranscribeCore

struct LiveView: View {
    @Bindable var model: AppModel

    var body: some View {
        LiveSession(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(L("Live"))
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem {
                    Toggle(isOn: $model.captionsVisible) { Label(L("Captions"), systemImage: "captions.bubble") }
                        .toggleStyle(.button)
                        .help(L(model.captionsVisible ? "Hide Captions" : "Show Captions") + " ⇧⌘C")
                }
            }
    }
}

/// The live page's content: the welcome page, or the session's transcript, with the panel at its foot. The transcript
/// changes with every word that is recognized; reading it here keeps those changes away from the page's toolbar,
/// and the panel only learns whether a transcript is shown.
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
        let record = record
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
        // A plain inset: `safeAreaBar` lightens the strip its bar stands on, a band across the page that
        // the transcript's fade under the bar makes unnecessary.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            LiveDock(model: model, showsTranscript: record != nil)
        }
    }
}

extension AppModel {
    /// A live session is starting, running or finishing: the live page's transport stands in for the composer.
    var liveSessionRunning: Bool {
        !queueRunning && !isPostProcessing && [.preparing, .recording, .paused, .finishing].contains(phase)
    }
}

/// The panel at the foot of the live page: the transport while a session runs, and the composer under the last
/// session's text. On the welcome page the composer stands in the middle instead.
private struct LiveDock: View {
    let model: AppModel
    let showsTranscript: Bool

    var body: some View {
        let running = model.liveSessionRunning
        ZStack {
            if running {
                TransportBar(model: model).docked().transition(.swap)
            } else if showsTranscript {
                SessionComposer(model: model, live: true).docked().transition(.swap)
            }
        }
        .animation(Motion.content, value: running)
    }
}

/// What the live page shows before the first session: the source, and under it the panel the session starts from.
private struct LiveWelcome: View {
    let model: AppModel

    var body: some View {
        let running = model.liveSessionRunning
        ScrollView {
            VStack(spacing: 28) {
                HeroSymbol(name: model.source.heroSymbol, active: model.phase == .preparing)
                ZStack {
                    if !running {
                        SessionComposer(model: model, live: true)
                            .padding(.horizontal, Measure.panelMargin)
                            .transition(.swap)
                    }
                }
            }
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
        .animation(Motion.content, value: running)
    }
}
