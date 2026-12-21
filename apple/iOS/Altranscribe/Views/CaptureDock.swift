import SwiftUI
import AltranscribeCore

/// Record in its glass ring: a red disc while idle, a red square while recording, so shape as well as colour says
/// which. While a start or a stop is under way the ring holds an activity indicator.
struct RecordButton: View {
    enum Kind { case large, bar, lowBar, small }
    let kind: Kind
    let model: AppModel
    var start: () -> Void = {}
    /// Inside a bar that is glass already, as the session bar: the square alone, without a ring of its own.
    var plain = false
    private var s = Scaled()

    init(kind: Kind, model: AppModel, start: @escaping () -> Void = {}, plain: Bool = false) {
        self.kind = kind; self.model = model; self.start = start; self.plain = plain
    }

    private var recording: Bool { model.isCapturing }
    private var busy: Bool { model.phase == .preparing || model.phase == .finishing }

    var body: some View {
        let disc = switch kind {
        case .large: s.recordDisc
        case .bar: s.barRecordDisc
        case .lowBar: s.lowBarRecordDisc
        case .small: s.smallRecordDisc
        }
        let side = recording ? disc / 2 : disc
        let corner = recording ? (kind == .small ? Radius.stopSquare / 2 : Radius.stopSquare) : side / 2
        let button = Button(action: tap) {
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
            // Without a ring the whole target is the label's: a tap near the square stops, not the bar around it.
            .frame(minWidth: plain ? Size.target : nil, minHeight: plain ? Size.target : nil)
            .contentShape(.rect)
            .animation(.smooth(duration: 0.25), value: recording)
        }
        Group {
            if plain { button.buttonStyle(.plain) } else { button.buttonStyle(.glass).buttonBorderShape(.circle) }
        }
        .frame(minWidth: Size.target, minHeight: Size.target)
        .disabled(model.phase == .finishing)
        .accessibilityLabel(label)
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: recording ? "stop.fill" : "record.circle") }
        // ⌘R is the menu's. ⌘. stays the system's: on a keyboard without Escape it closes what is open.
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

/// What the next session runs on and gives, in words — "Gemini  Auto", "Gemini  → Chinese" — beside Record, where
/// Translate puts its languages. It is a menu of the next session's choices: what stands in its way, as things to do,
/// when anything does; the speech model; Translate To and Language as submenus; then the switches. Each speech model's
/// own models, and the LLM, are chosen in Settings.
struct PairMenu: View {
    @Environment(AppModel.self) private var model
    let vocabulary: () -> Void
    /// The room its words have, where the bar around it doesn't say: a phone's bottom row.
    var room: CGFloat?

    var body: some View {
        @Bindable var model = model
        let pair = model.pairLabel
        Menu {
            // What stands in the way of the next session, or would leave it short, as the things to do about it.
            let issues = model.setupIssues
            if !issues.isEmpty {
                Section {
                    ForEach(issues, id: \.self) { issue in
                        Button(issue.action) { model.fix(issue) }
                    }
                }
            }
            Section {
                Picker(T("Speech Model"), selection: engine) {
                    ForEach(model.speechEngines, id: \.self) { Text(speechServiceName($0)).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Menu {
                Picker(L("Translate To"), selection: translation) {
                    Text(L("Off")).tag(String?.none)
                    Divider()
                    ForEach(model.translationChoices, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                // OpenAI's and Gemini's speech models translate as they listen, or the LLM does: under a title of its
                // own, so the pair isn't read as two more languages.
                if pair.to != nil, model.speechModelTranslates {
                    // Under a title of its own — a picker's group shows none in a menu — each checked when it is the one.
                    Section(T("Translate With")) {
                        Toggle(T("Speech Model"), isOn: Binding { model.translatesWithEngine } set: { if $0 { model.translatesWithEngine = true } })
                        Toggle(T("LLM"), isOn: Binding { !model.translatesWithEngine } set: { if $0 { model.translatesWithEngine = false } })
                    }
                }
            } label: {
                Text(L("Translate To"))
                Text(pair.to ?? L("Off"))
            }
            if model.choosesSpokenLanguage {
                Menu {
                    Picker(L("Language"), selection: $model.spokenLanguage) {
                        ForEach(model.languageChoices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Text(L("Language"))
                    Text(pair.from)
                }
            }
            Section {
                Toggle(L("Summary"), isOn: $model.summaryOn)
                Toggle(L("Save Recording"), isOn: saveRecording)
                Toggle(L("Reduce Background Noise"), isOn: reduceNoise)
            }
            if model.takesVocabulary {
                Button(L("Vocabulary") + "…", action: vocabulary)
            }
        } label: {
            let label = PairLabel(engine: speechServiceName(model.settings.speechProvider), from: pair.from, to: pair.to,
                                  warns: !model.setupIssues.isEmpty)
            if let room { Capped(width: room) { label } } else { label }
        }
        // Top to bottom as written, wherever it opens from: the languages from Off and Chinese down.
        .menuOrder(.fixed)
        .lineLimit(1)
        .accessibilityLabel(T("Speech Model and Language"))
        .accessibilityValue(spokenValue)
    }

    private var spokenValue: String {
        let pair = model.pairLabel
        let parts = [speechServiceName(model.settings.speechProvider), pair.from]
            + (pair.to.map { [L("Translate To") + " " + $0] } ?? [])
            + (model.setupIssues.isEmpty ? [] : [T("Needs Setup")])
        return parts.joined(separator: ", ")
    }

    /// The speech model the next session runs on; one whose key isn't saved asks for it first, and stays unchosen if
    /// the key sheet is closed without one.
    private var engine: Binding<SpeechProvider> {
        Binding { model.settings.speechProvider } set: { model.pick(engine: $0) }
    }

    private var translation: Binding<String?> {
        Binding { model.translationTarget } set: { model.translate(to: $0) }
    }

    /// The longest language name in the interface's language, as the capsule could show it: one heard or translated
    /// into, or Auto.
    static var widestLanguage: String {
        let font = UIFont.preferredFont(forTextStyle: .body)
        return (AppSettings.languages.filter { $0.0 != "auto" }.map(\.1) + [T("Auto")])
            .max { ($0 as NSString).size(withAttributes: [.font: font]).width < ($1 as NSString).size(withAttributes: [.font: font]).width } ?? ""
    }

    private var saveRecording: Binding<Bool> {
        Binding { model.settings.keepsRecording } set: { model.settings.saveRecording = $0 }
    }

    private var reduceNoise: Binding<Bool> {
        Binding { model.settings.microphoneVoiceProcessing == true } set: { model.settings.microphoneVoiceProcessing = $0 ? true : nil }
    }
}

/// The capsule's words: the speech model, then what the next session listens for or translates into — the model in
/// the primary colour, the language after it in the secondary one, a space between and no mark. Short of room the
/// arrow goes, then the language; the model's name stays, on one line. A small orange mark before it when something
/// needs setting up.
struct PairLabel: View {
    let engine: String
    let from: String
    let to: String?
    let warns: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(to.map { Text("\(Image(systemName: "arrow.right")) \($0)") } ?? Text(from))
            if let to { line(Text(to)) }
            line(nil)
        }
        // As tall as a target inside its glass.
        .frame(minHeight: Size.glassLabel)
    }

    private func line(_ language: Text?) -> some View {
        HStack(spacing: Space.x8) {
            HStack(spacing: Space.x4) {
                if warns {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Text(engine).foregroundStyle(.primary)
            }
            if let language { language.foregroundStyle(.secondary) }
        }
    }
}

/// Offers what it holds no more than a width, and takes the size it asks for then: a view that picks its form by the
/// room it is given gets that room, also where its container only asks how wide it would like to be, as a bar does.
struct Capped: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let held = subviews.first else { return .zero }
        return held.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? width, width), height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The bottom of the library: Record, centred where the thumb rests.
struct CaptureDock: View {
    let model: AppModel
    let start: () -> Void
    let vocabulary: () -> Void
    let namespace: Namespace.ID
    @Environment(\.isSearching) private var searching
    @Environment(\.layoutMetrics) private var metrics

    var body: some View {
        // A phone's keyboard takes the foot while searching; an iPad searches at the top, and Record stays.
        if !searching || UIDevice.current.userInterfaceIdiom == .pad {
            // Record in the middle, and beside it what it will listen for and translate into — where a translator
            // keeps its languages.
            DockLayout(spacing: Space.x12) {
                PairMenu(vocabulary: vocabulary)
                    .buttonStyle(.glass)
                    .disabled(model.phase != .idle)
                RecordButton(kind: .large, model: model, start: start)
                    .matchedTransitionSource(id: SessionTransition.id, in: namespace)
                // The capsule at its widest for this speech model in this language, a mark included, unseen: Record keeps
                // its place whatever language it says, with a mark or without.
                Button {} label: {
                    PairLabel(engine: speechServiceName(model.settings.speechProvider), from: PairMenu.widestLanguage,
                              to: PairMenu.widestLanguage, warns: true)
                        .lineLimit(1)
                }
                .buttonStyle(.glass)
                .hidden()
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .padding(.horizontal, metrics.margin)
            .padding(.top, Space.x12)
            .padding(.bottom, Space.x8)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
    }
}

/// The language capsule at the leading edge and Record in the middle, where the thumb finds it: when the capsule at its
/// widest — the third view, unseen — needs more room than the middle leaves, Record stands right of it, in the same
/// place whatever the capsule says; only when even that is too wide does it go as far right as there is room.
private struct DockLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.prefix(2).map { $0.sizeThatFits(.unspecified) }
        let natural = sizes.reduce(.zero) { $0 + $1.width } + spacing
        return CGSize(width: proposal.width ?? natural, height: sizes.map(\.height).max() ?? .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 2 else { return }
        let words = subviews[0].sizeThatFits(.unspecified)
        let record = subviews[1].sizeThatFits(.unspecified)
        let widest = subviews.count > 2 ? max(words.width, subviews[2].sizeThatFits(.unspecified).width) : words.width
        if subviews.count > 2 { subviews[2].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified) }
        let centred = bounds.midX - record.width / 2
        let recordX = max(centred, min(bounds.minX + widest + spacing, bounds.maxX - record.width))
        let room = max(.zero, recordX - spacing - bounds.minX)
        let pair = subviews[0].sizeThatFits(ProposedViewSize(width: room, height: nil))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: min(pair.width, room), height: nil))
        subviews[1].place(at: CGPoint(x: recordX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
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
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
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
    /// In a bottom bar's row, which places it: no room of its own around it.
    var inBar = false
    @Environment(\.layoutMetrics) private var metrics
    @Environment(\.dynamicTypeSize) private var typeSize
    private var s = Scaled()

    init(model: AppModel, open: @escaping () -> Void, namespace: Namespace.ID, inset: Bool = true, inBar: Bool = false) {
        self.model = model; self.open = open; self.namespace = namespace; self.inset = inset; self.inBar = inBar
    }

    var body: some View {
        HStack(spacing: Space.x12) {
            HStack(spacing: Space.x12) {
                SessionStatus(model: model, compact: true)
                // At the largest sizes the time and Stop take the bar; the words are on the session's page.
                if !typeSize.isAccessibilitySize {
                    LatestWords(text: model.latestLine)
                        .accessibilityHidden(true)
                } else {
                    Spacer(minLength: .zero)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: L("Open Transcript"), open)
            // The session screen's Stop, small: the red square in the bar's own glass.
            RecordButton(kind: .small, model: model, plain: true)
        }
        .padding(.leading, Space.x20)
        .padding([.vertical, .trailing], Space.x4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .contentShape(.capsule)
        .onTapGesture(perform: open)
        .matchedTransitionSource(id: SessionTransition.id, in: namespace)
        .frame(maxWidth: inBar ? .infinity : metrics.textWidth(s.measure))
        .padding(.horizontal, inset && !inBar ? metrics.margin : .zero)
        .padding(.top, inBar ? .zero : Space.x12)
        .padding(.bottom, inBar ? .zero : Space.x8)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// The newest words of a running session on one line: as many whole words as the bar has room for, after an ellipsis
/// when earlier ones went.
private struct LatestWords: View {
    let text: String
    @State private var width: CGFloat = .zero
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Text(shown)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var shown: String {
        guard width > .zero else { return "" }
        let font = UIFont.preferredFont(forTextStyle: .subheadline,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize)))
        let room = width.rounded(.down)
        return CaptionsView.latestWords(text) { words in
            let whole = words.startIndex == words.base.startIndex
            return ((whole ? "" : "…") + words as NSString).size(withAttributes: [.font: font]).width <= room
        }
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
    /// Still, without the level: captions with their controls away, so the screen can rest for hours.
    var quiet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var s = Scaled()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
            switch model.phase {
            case .paused:
                Image(systemName: "pause.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                SessionClock(model: model).foregroundStyle(.secondary)
            case .finishing:
                SessionClock(model: model).foregroundStyle(.secondary)
            default:
                Image(systemName: "circle.fill")
                    .font(compact ? .caption2 : .footnote)
                    .baselineOffset(compact ? .zero : Optical.dotLift)
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse, options: .repeat(.continuous), isActive: !reduceMotion && !quiet)
                    .accessibilityHidden(true)
                SessionClock(model: model)
            }
            if model.phase == .recording || model.phase == .paused {
                if model.isOffline || model.translationOffline {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(.secondary)
                        .symbolEffect(.pulse, options: .repeat(.continuous), isActive: !reduceMotion && !quiet)
                        .accessibilityHidden(true)
                } else if !compact && !quiet && model.phase == .recording {
                    LevelBars(levels: model.levels)
                        .frame(width: s.levelBar + Space.x4, height: s.levelBar)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                }
            }
        }
        .font(compact ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel { label in
            switch model.phase {
            case .finishing: Text(T("Finishing…"))
            case .paused: Text(L("Paused")); label
            default: Text(T("Recording Now")); label
            }
        }
        .accessibilityValue(model.isOffline || model.translationOffline ? T("Offline") : "")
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
        .accessibilityShowsLargeContentViewer { Label(paused ? L("Resume") : L("Pause"), systemImage: paused ? "play.fill" : "pause.fill") }
    }
}
