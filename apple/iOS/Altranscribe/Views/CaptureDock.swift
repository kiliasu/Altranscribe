import SwiftUI
import AltranscribeCore

/// Record in its glass ring: a red disc while idle, a red square while recording, so shape as well as colour says
/// which. While a start or a stop is under way the ring holds an activity indicator.
struct RecordButton: View {
    enum Kind { case large, small }
    let kind: Kind
    let model: AppModel
    var start: () -> Void = {}
    private var s = Scaled()

    init(kind: Kind, model: AppModel, start: @escaping () -> Void = {}) {
        self.kind = kind; self.model = model; self.start = start
    }

    private var recording: Bool { model.isCapturing }
    private var busy: Bool { model.phase == .preparing || model.phase == .finishing }

    var body: some View {
        let disc = kind == .large ? s.recordDisc : s.smallRecordDisc
        let side = recording ? disc / 2 : disc
        let corner = recording ? (kind == .large ? Radius.stopSquare : Radius.stopSquare / 2) : side / 2
        Button(action: tap) {
            ZStack {
                if busy {
                    ProgressView()
                } else {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .fill(Color.red)
                        .frame(width: side, height: side)
                }
            }
            .frame(width: disc, height: disc)
            .animation(.smooth(duration: 0.25), value: recording)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .frame(minWidth: Size.target, minHeight: Size.target)
        .disabled(model.phase == .finishing)
        .accessibilityLabel(label)
        .keyboardShortcut(recording ? "." : "r", modifiers: .command)
    }

    private var label: String {
        switch model.phase {
        case .preparing: L("Cancel")
        case .recording, .paused: L("Stop")
        case .finishing: T("Finishing…")
        case .idle: L("Start Transcription")
        }
    }

    private func tap() {
        switch model.phase {
        case .idle: start()
        case .preparing: model.cancelStart()
        case .recording, .paused: model.stop()
        case .finishing: break
        }
    }
}

/// What the next session hears and gives, in words — "English", "Auto → Chinese" — at the top of the library, where
/// Translate puts its languages. It opens Options.
struct PairButton: View {
    let model: AppModel
    let action: () -> Void

    var body: some View {
        let pair = model.pairLabel
        Button(action: action) {
            if let to = pair.to {
                Text("\(pair.from) \(Image(systemName: "arrow.right")) \(to)")
            } else {
                // One word alone says nothing about what it is; the symbol says language.
                Text("\(Image(systemName: "translate")) \(pair.from)")
            }
        }
        .lineLimit(1)
        .accessibilityLabel(L("Language"))
        .accessibilityValue(pair.to.map { pair.from + ", " + L("Translate To") + " " + $0 } ?? pair.from)
    }
}

/// The bottom of the library: Record, centred where the thumb rests.
struct CaptureDock: View {
    let model: AppModel
    let start: () -> Void
    let namespace: Namespace.ID
    @Environment(\.isSearching) private var searching

    var body: some View {
        if !searching {
            RecordButton(kind: .large, model: model, start: start)
                .matchedTransitionSource(id: SessionTransition.id, in: namespace)
                .padding(.top, Space.x12)
                .padding(.bottom, Space.x8)
                .frame(maxWidth: .infinity)
        }
    }
}

/// The small Record a page shows when the library, and its dock, are out of sight.
struct SmallRecord: View {
    let model: AppModel
    let start: () -> Void

    var body: some View {
        RecordButton(kind: .small, model: model, start: start)
            .padding(.top, Space.x12)
            .padding(.bottom, Space.x8)
            .frame(maxWidth: .infinity)
    }
}

/// The running session when its screen isn't in front: the dot and time, its newest words, Stop. Tapping it brings
/// the session back.
struct SessionBar: View {
    let model: AppModel
    let open: () -> Void
    let namespace: Namespace.ID
    /// Whether the page around the bar already keeps it off the screen's edges, as a list's bottom bar does.
    var inset = true
    @Environment(\.layoutMetrics) private var metrics
    private var s = Scaled()

    init(model: AppModel, open: @escaping () -> Void, namespace: Namespace.ID, inset: Bool = true) {
        self.model = model; self.open = open; self.namespace = namespace; self.inset = inset
    }

    var body: some View {
        HStack(spacing: Space.x12) {
            HStack(spacing: Space.x12) {
                SessionStatus(model: model, compact: true)
                Text(model.latestLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: L("Open Transcript"), open)
            Button(action: model.stop) {
                ZStack {
                    if model.phase == .finishing { ProgressView().tint(.white) } else { Image(systemName: "stop.fill") }
                }
                .frame(width: Size.glassLabel, height: Size.glassLabel)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .tint(.red)
            .disabled(model.phase == .finishing)
            .accessibilityLabel(L("Stop"))
        }
        .padding(.leading, Space.x20)
        .padding([.vertical, .trailing], Space.x8)
        .glassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
        .onTapGesture(perform: open)
        .matchedTransitionSource(id: SessionTransition.id, in: namespace)
        .frame(maxWidth: metrics.textWidth(s.measure))
        .padding(.horizontal, inset ? metrics.margin : .zero)
        .padding(.top, Space.x12)
        .padding(.bottom, Space.x8)
        .frame(maxWidth: .infinity)
    }
}

/// The zoom between the dock or the session bar and the session screen.
enum SessionTransition {
    static let id = "session"
}

/// A running session's state: the red dot and the time; the level, or the sign that the connection is away.
struct SessionStatus: View {
    let model: AppModel
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var s = Scaled()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
            switch model.phase {
            case .paused:
                Image(systemName: "pause.fill").foregroundStyle(.secondary)
                SessionClock(model: model).foregroundStyle(.secondary)
            case .finishing:
                SessionClock(model: model).foregroundStyle(.secondary)
            default:
                Image(systemName: "circle.fill")
                    .font(compact ? .caption2 : .footnote)
                    .baselineOffset(compact ? .zero : Optical.dotLift)
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse, options: .repeat(.continuous), isActive: !reduceMotion)
                SessionClock(model: model)
            }
            if model.phase == .recording || model.phase == .paused {
                if model.isOffline {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(.secondary)
                        .symbolEffect(.pulse, options: .repeat(.continuous), isActive: !reduceMotion)
                } else if !compact && model.phase == .recording {
                    LevelBars(levels: model.levels)
                        .frame(width: s.levelBar + Space.x4, height: s.levelBar)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                }
            }
        }
        .font(compact ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
        .accessibilityElement(children: .combine)
        .accessibilityLabel { label in
            switch model.phase {
            case .finishing: Text(T("Finishing…"))
            case .paused: Text(L("Paused")); label
            default: Text(L("Recording")); label
            }
        }
        .accessibilityValue(model.isOffline ? T("Offline") : "")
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

/// Pause, or Resume while paused; it keeps its place while the session is finishing.
struct PauseButton: View {
    let model: AppModel

    var body: some View {
        let paused = model.phase == .paused
        Button(action: model.togglePause) {
            Image(systemName: paused ? "play.fill" : "pause.fill")
                .contentTransition(.symbolEffect(.replace))
                .offset(x: paused ? Optical.playNudge : .zero)
                .font(.title3)
                .frame(width: Size.glassLabel, height: Size.glassLabel)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .frame(minWidth: Size.target, minHeight: Size.target)
        .opacity(model.phase == .finishing ? 0 : 1)
        .disabled(model.phase == .finishing)
        .accessibilityLabel(paused ? L("Resume") : L("Pause"))
    }
}
