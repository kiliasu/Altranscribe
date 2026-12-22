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

/// The live page's content: the session's transcript, or the start page until the first session, with the bar at its foot.
/// The transcript changes with every word that is recognized; reading it here keeps those changes away from the
/// page's toolbar, and the bar does not read it at all.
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
        // A new session's transcript takes the start page's place; starting another blurs it away.
        let record = record
        ZStack {
            if let record {
                TranscriptScroll(record: record, live: live, reviewModel: model) { record in
                    RecordHeader(model: model, record: record, compact: true)
                }
                .transition(.page)
            } else {
                LiveHome(model: model).transition(.page)
            }
        }
        .animation(Motion.content, value: record?.id)
        // A plain inset: `safeAreaBar` lightens the strip its bar stands on, a band across the page that
        // the transcript's fade under the bar makes unnecessary.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            LiveDock(model: model)
        }
    }
}

extension AppModel {
    /// A live session is starting, running or finishing: the live page's transport stands in for the bar.
    var liveSessionRunning: Bool {
        !queueRunning && !isPostProcessing && [.preparing, .recording, .paused, .finishing].contains(phase)
    }
}

/// The foot of the live page: the bar a session starts from, and the transport in its place while one runs.
private struct LiveDock: View {
    let model: AppModel

    var body: some View {
        let running = model.liveSessionRunning
        ZStack {
            if running {
                TransportBar(model: model).docked().transition(.swap)
            } else {
                CaptureBar(model: model, live: true).docked().transition(.swap)
            }
        }
        .animation(Motion.content, value: running)
    }
}
