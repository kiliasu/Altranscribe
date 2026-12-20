import SwiftUI
import AltranscribeCore

/// The capture controls in the bottom toolbar: Options and Start while idle; the session's status, Pause and Stop while
/// it runs. They sit with the library, and go with the transcript when the library is out of sight.
struct CaptureToolbar: ToolbarContent {
    let model: AppModel
    var showsSearch = false
    let start: () -> Void
    let open: () -> Void
    var options: () -> Void = {}

    var body: some ToolbarContent {
        if showsSearch {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
        if model.isCapturing || model.phase == .finishing {
            if showsSearch { ToolbarSpacer(.fixed, placement: .bottomBar) }
            ToolbarItem(placement: .bottomBar) { SessionStatus(model: model, open: open) }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            if model.phase != .finishing {
                ToolbarItem(placement: .bottomBar) {
                    Button(action: model.togglePause) {
                        Label(model.phase == .paused ? L("Resume") : L("Pause"),
                              systemImage: model.phase == .paused ? "mic.fill" : "pause.fill")
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button(action: model.stop) { Label(L("Stop"), systemImage: "stop.fill") }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                }
            }
        } else {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(action: options) { Label(L("Options"), systemImage: "slider.horizontal.3") }
                    .disabled(model.phase != .idle)
            }
            ToolbarItem(placement: .bottomBar) { StartButton(model: model, start: start) }
        }
    }
}

/// Start, or the indicator of a start under way that a second tap cancels.
private struct StartButton: View {
    let model: AppModel
    let start: () -> Void

    var body: some View {
        let preparing = model.phase == .preparing
        Button {
            preparing ? model.cancelStart() : start()
        } label: {
            if preparing {
                ProgressView().tint(Color(.systemBackground))
            } else {
                Label(L("Start Transcription"), systemImage: "mic.fill")
            }
        }
        .buttonStyle(.glassProminent)
        .accessibilityLabel(preparing ? L("Cancel") : L("Start Transcription"))
    }
}

/// What a running session shows in the bar: the red dot, the time, the level; paused, a still glyph and the time.
struct SessionStatus: View {
    let model: AppModel
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                switch model.phase {
                case .finishing:
                    ProgressView()
                    Text(T("Finishing…"))
                case .paused:
                    Image(systemName: "pause.fill").foregroundStyle(.secondary)
                    SessionClock(model: model).foregroundStyle(.secondary)
                default:
                    RecordingDot()
                    SessionClock(model: model)
                    LevelBars(levels: model.levels)
                }
            }
            .font(.body.weight(.medium))
            .padding(.horizontal, 6)
        }
        // VoiceOver reads the state, then the clock as it stands when it reads it.
        .accessibilityElement(children: .combine)
        .accessibilityLabel { label in
            switch model.phase {
            case .finishing: Text(T("Finishing…"))
            case .paused: Text(L("Paused")); label
            default: Text(L("Recording")); label
            }
        }
        .accessibilityAction(named: L("Open Transcript"), open)
    }
}

/// The session's running time. The system moves the digits, so the app writes nothing each second.
struct SessionClock: View {
    let model: AppModel

    var body: some View {
        if let start = model.clockStart {
            Text(timerInterval: start...Date.distantFuture, pauseTime: model.clockPausedAt, countsDown: false, showsHours: true)
                .monospacedDigit()
        } else {
            Text(clock(0)).monospacedDigit()
        }
    }
}
