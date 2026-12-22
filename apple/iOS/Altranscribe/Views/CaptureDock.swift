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

/// What the next session runs on and gives, in words — "Gemini", "Gemini → Chinese" — beside Record, where Translate
/// puts its languages. It is a menu of the next session's choices: what stands in its way, as things to do, when
/// anything does; the speech model; Translate To and Language as submenus; then the switches. Each speech model's own
/// models, and the LLM, are chosen in Settings.
struct PairMenu: View {
    @Environment(AppModel.self) private var model
    let vocabulary: () -> Void
    /// The room its words have in a phone's bottom row, where the bar only asks how wide they'd like to be: there the
    /// capsule is its own glass, as tall as the row's others.
    var room: CGFloat?

    var body: some View {
        @Bindable var model = model
        let pair = model.pairLabel
        let chain = ModelChain(model.sessionSettings)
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
            // Under a title of its own — a picker's group shows none in a menu — each checked when it is the one; one
            // whose key isn't saved asks for it first, and stays unchosen if the key sheet is closed without one.
            // Each with the model it would run the next session with.
            Section(T("Speech Model")) {
                ForEach(model.speechEngines, id: \.self) { engine in
                    Toggle(isOn: Binding { model.settings.speechProvider == engine } set: { if $0 { model.pick(engine: engine) } }) {
                        Text(speechServiceName(engine))
                        if let name = model.sessionSettings.liveModel(of: engine) { Text(modelName(name)) }
                    }
                }
            }
            Menu {
                Picker(L("Translate To"), selection: translation) {
                    Text(L("Off")).tag(String?.none)
                    Divider()
                    ForEach(model.translationChoices, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Text(L("Translate To"))
                Text(pair.to ?? L("Off"))
            }
            // OpenAI's and Gemini's speech models translate as they listen, or the LLM does: the one checked, and the
            // model that either would be.
            if pair.to != nil, model.speechModelTranslates {
                Section(T("Translate With")) {
                    Toggle(isOn: Binding { model.translatesWithEngine } set: { if $0 { model.translatesWithEngine = true } }) {
                        Text(T("Speech Model"))
                        Text(modelName(model.settings.liveSpeechModel(direct: true)))
                    }
                    Toggle(isOn: Binding { !model.translatesWithEngine } set: { if $0 { model.translatesWithEngine = false } }) {
                        Text(T("LLM"))
                        Text(model.settings.llmModel ?? LLMChoice(model.settings).name)
                    }
                }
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
            // The language heard only when one is chosen by hand: "Auto" after a model's name reads as part of it.
            let label = PairLabel(chain: chain, from: model.choosesSpokenLanguage && model.spokenLanguage != "auto" ? pair.from : nil,
                                  warns: !model.setupIssues.isEmpty, room: room.map { max(.zero, $0) })
            if room != nil {
                label
                    .padding(.horizontal, Space.x12)
                    .frame(minHeight: Size.barItem)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(.capsule)
            } else {
                label
            }
        }
        // Top to bottom as written, wherever it opens from: the languages from Off and Chinese down.
        .menuOrder(.fixed)
        .lineLimit(1)
        .accessibilityLabel(T("Speech Model and Language"))
        .accessibilityValue(spokenValue(chain))
    }

    /// Who does what, said as a sentence, then the language listened for, when it can be chosen, and what is missing.
    private func spokenValue(_ chain: ModelChain) -> String {
        let parts = [chain.spoken] + (model.choosesSpokenLanguage ? [L("Language") + ": " + model.pairLabel.from] : [])
            + (model.setupIssues.isEmpty ? [] : [T("Needs Setup")])
        return parts.joined(separator: ", ")
    }

    private var translation: Binding<String?> {
        Binding { model.translationTarget } set: { model.translate(to: $0) }
    }

    private var saveRecording: Binding<Bool> {
        Binding { model.settings.keepsRecording } set: { model.settings.saveRecording = $0 }
    }

    private var reduceNoise: Binding<Bool> {
        Binding { model.settings.microphoneVoiceProcessing == true } set: { model.settings.microphoneVoiceProcessing = $0 ? true : nil }
    }
}

/// The capsule's words: the chain of who does the next session's work, a small arrow between one and the next — the
/// models in the primary colour, the language they end in in the secondary one — or, with nothing to translate, the
/// speech model and the language it listens for when one is chosen by hand, after the symbol that says language. Short
/// of room the words get a little smaller, then the language goes with its mark. The speech model and the LLM that
/// translates stay: one over the other where a line can't hold both, and cut short only when nothing else is left. A
/// small orange mark before them when something needs setting up.
struct PairLabel: View {
    let chain: ModelChain
    /// The language listened for, when chosen rather than left to the model.
    let from: String?
    let warns: Bool
    /// Where the room is known beforehand — a phone's bottom row — the forms are tried in that room, both when the
    /// label is measured and when it is placed: a menu's button in a bar offers its label a room of its own choosing,
    /// and not the same each time it asks. Elsewhere the label tries its forms in the room it is given.
    var room: CGFloat?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let room {
            Capped(width: room) { words }
                // Its own size, which the bar's button can't squeeze into another form.
                .fixedSize()
        } else {
            words
        }
    }

    /// The parts on one line, at a step of their size, or the two models on a line each.
    private enum Form: Hashable { case line([ModelChain.Part], CGFloat), stack([ModelChain.Part]) }

    private var forms: [Form] {
        let lines = chain.forms(heard: from)
        // With nothing to translate the words keep their size: the language heard goes when it doesn't fit.
        guard chain.target != nil else { return lines.map { .line($0, 1) } }
        let least = lines.last ?? []
        guard least.count > 1 else { return lines.flatMap { parts in Fit.steps.map { .line(parts, $0) } } }
        // Words set larger on purpose go under one another before they are made smaller.
        let steps = typeSize > .large ? [1] : Fit.steps
        return lines.flatMap { parts in steps.map { .line(parts, $0) } } + [.stack(least)]
    }

    private var words: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(forms, id: \.self) { form in
                switch form {
                case .line(let parts, let step):
                    HStack(spacing: Space.x4) {
                        mark
                        ForEach(parts, id: \.self) { text($0, follows: $0 != parts.first, step: step) }
                    }
                    .font(.subheadline.scaled(by: step))
                case .stack(let parts):
                    VStack(alignment: .leading, spacing: .zero) {
                        ForEach(parts, id: \.self) { part in
                            HStack(spacing: Space.x4) {
                                if part == parts.first { mark }
                                text(part, follows: part != parts.first)
                            }
                        }
                    }
                    // Both lines within the height of a bar's items.
                    .font(.footnote.leading(.tight))
                    .minimumScaleFactor(Fit.least)
                }
            }
        }
        // As tall as a target inside its glass.
        .frame(minHeight: Size.glassLabel)
    }

    /// A part's name, after a small arrow when it follows another. A language heard goes after the symbol that says
    /// language: alone behind a model's name it could read as part of it.
    private func text(_ part: ModelChain.Part, follows: Bool, step: CGFloat = 1) -> Text {
        let name: Text, link: String
        switch part {
        case .model(let model): (name, link) = (Text(model).foregroundStyle(.primary), "arrow.right")
        case .language(let language): (name, link) = (Text(language).foregroundStyle(.secondary), "arrow.right")
        case .heard(let language): (name, link) = (Text(language).foregroundStyle(.secondary), "translate")
        }
        guard follows else { return name }
        return Text("\(Text(Image(systemName: link)).font(.caption2.scaled(by: step)).foregroundStyle(.secondary)) \(name)")
    }

    @ViewBuilder private var mark: some View {
        if warns {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
    }
}

/// Offers what it holds a width — when measured and when placed — and takes the size it asks for then: a view that
/// picks its form by the room it is given gets that room, whatever its container offers.
struct Capped: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let held = subviews.first else { return .zero }
        return held.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: width, height: bounds.height))
    }
}

/// The language and Record in a phone's bottom row: one item, from where the row's glass starts to Record, which stands
/// on the middle line of the screen — where the transcript's page has it, whatever the language says. The row says
/// neither where it puts the item nor how far inside its glass edge: where the item is, measured, places Record, and
/// the item reaches back over the row's own inset, so the language's glass starts as far from its side as search's
/// ends from the other.
struct BarDock: View {
    let model: AppModel
    let start: () -> Void
    let vocabulary: () -> Void
    let namespace: Namespace.ID
    /// The phone on its side: Record as tall as the row's others.
    let low: Bool
    /// Under a sheet, through whose glass Record's red would show.
    let covered: Bool
    /// While the row may be drawn otherwise than at rest — a sheet over the page, search open above the keyboard —
    /// where it puts the item isn't taken as where it puts it.
    let unsettled: Bool
    /// Where the row put this item, from the window's leading edge, once measured: for each width the window has had.
    @Binding var placed: [CGFloat: CGFloat]
    /// Takes another place for the same width, once the row has been still for a moment.
    @State private var settling: Task<Void, Never>?
    private var s = Scaled()

    init(model: AppModel, start: @escaping () -> Void, vocabulary: @escaping () -> Void, namespace: Namespace.ID, low: Bool,
         covered: Bool, unsettled: Bool, placed: Binding<[CGFloat: CGFloat]>) {
        self.model = model; self.start = start; self.vocabulary = vocabulary; self.namespace = namespace
        self.low = low; self.covered = covered; self.unsettled = unsettled; _placed = placed
    }

    var body: some View {
        let window = Self.windowWidth
        let middle = window / 2 - Self.edge(window: window, placed: placed)
        // Record in its glass ring, and the capsule's own glass around its words.
        let ring = max(Size.target, (low ? s.lowBarRecordDisc : s.barRecordDisc) + Size.recordGlass)
        DockLayout(spacing: Space.x8, middle: middle) {
            PairMenu(vocabulary: vocabulary, room: middle - ring / 2 - Space.x8 - Space.x12 * 2)
                .menuStyle(.button)
                .buttonStyle(.plain)
                .disabled(model.phase != .idle)
                #if DEBUG
                // On a device, with metrics on: where the capsule ends, read without a picture of the library.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    DebugMetrics.note(String(format: "bar capsule %.1f–%.1f in %.0f", frame.minX, frame.maxX, Self.windowWidth))
                }
                #endif
            // A size the bar holds, still the largest in its row; on its side, as tall as the row's others.
            RecordButton(kind: low ? .lowBar : .bar, model: model, start: start)
                .offset(y: low ? .zero : -Size.barRecordLift)
                .opacity(covered ? .zero : 1)
                .animation(.smooth(duration: 0.2), value: covered)
                .matchedTransitionSource(id: SessionTransition.id, in: namespace)
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    DebugMetrics.note(String(format: "bar record %.1f–%.1f, middle %.1f of %.0f", frame.minX, frame.maxX, frame.midX,
                                             Self.windowWidth))
                }
                #endif
        }
        .padding(.leading, -Size.barItemInset)
        // Unseen for the moment before there is a window, rather than drawn without a middle.
        .opacity(window > .zero ? 1 : .zero)
        // Where the row put it — nothing it decides itself, as the item hugs the row's start — with the window's width
        // as it is at that moment, so a turn's new place isn't filed under the old width. Only a place the row could
        // have put it at rest, inside the window: a width's first is taken at once, so Record turns with the phone; any
        // other waits until the row is still. As search closes the row moves the item by the item's own width, which
        // is made from this place: taken as they come, the two would lay each other out without end and freeze the app.
        .onGeometryChange(for: Placement.self) { Placement(x: $0.frame(in: .global).minX, unsettled: unsettled) } action: { placement in
            settling?.cancel()
            let width = Self.windowWidth
            let x = placement.x
            guard !placement.unsettled, width > .zero, x > .zero, x < width / 4 else { return }
            guard let known = placed[width] else { placed[width] = x; return }
            guard abs(x - known) >= 0.5 else { return }
            settling = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled, width == Self.windowWidth { placed[width] = x }
            }
        }
        .onDisappear { settling?.cancel() }
    }

    private struct Placement: Equatable {
        let x: CGFloat
        let unsettled: Bool
    }

    /// The phone's window as it is now — the one in front: read when it is needed rather than after the page has heard
    /// of a turn.
    static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow
    }

    static var windowWidth: CGFloat { window?.bounds.width ?? .zero }

    /// Where a phone's bottom row starts its glass, from the window's leading edge: as measured for this width, or
    /// until then where a phone upright has it.
    static func edge(window: CGFloat, placed: [CGFloat: CGFloat]) -> CGFloat {
        placed[window].map { $0 - Size.barItemInset } ?? Size.bottomBarInset
    }

    /// The same for what may only be too narrow, never too wide, before it is measured — a running session's bar,
    /// which the row would otherwise put away: inside the window's safe area.
    static func safeEdge(window: CGFloat, placed: [CGFloat: CGFloat]) -> CGFloat {
        placed[window].map { $0 - Size.barItemInset } ?? (Self.window?.safeAreaInsets.left ?? .zero) + Size.bottomBarInset
    }
}

/// The bottom of the library: Record, centred where the thumb rests — at the trailing edge of a wide window's sidebar.
struct CaptureDock: View {
    let model: AppModel
    let start: () -> Void
    let vocabulary: () -> Void
    let namespace: Namespace.ID
    /// A wide window's sidebar: Record at the trailing edge, the capsule the rest.
    var trailing = false
    @Environment(\.isSearching) private var searching
    @Environment(\.layoutMetrics) private var metrics

    var body: some View {
        // A phone's keyboard takes the foot while searching; an iPad searches at the top, and Record stays.
        if !searching || UIDevice.current.userInterfaceIdiom == .pad {
            // Record in the middle, and beside it what it will listen for and translate into — where a translator
            // keeps its languages.
            DockLayout(spacing: Space.x12, trailing: trailing) {
                PairMenu(vocabulary: vocabulary)
                    .buttonStyle(.glass)
                    .disabled(model.phase != .idle)
                RecordButton(kind: .large, model: model, start: start)
                    .matchedTransitionSource(id: SessionTransition.id, in: namespace)
            }
            .padding(.horizontal, metrics.margin)
            .padding(.top, Space.x12)
            .padding(.bottom, Space.x8)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
    }
}

/// The language capsule at the leading edge and Record on the middle line, where the thumb finds it and where the
/// transcript's page has it too — or, in a wide window's sidebar, at the trailing edge: the capsule has the room left
/// of Record, whatever it says. Short of it, its words get shorter; Record never moves.
struct DockLayout: Layout {
    let spacing: CGFloat
    /// Where the middle line is, from this layout's leading edge, when the layout is only the leading part of the row it
    /// is the middle of — a phone's bottom bar, whose row starts at its inset. Without it, the layout's own middle.
    var middle: CGFloat?
    /// Record at the trailing edge instead, as far from it as the capsule is from the leading one: a wide window's
    /// sidebar, beside its transcript, where the middle would leave the capsule only a name.
    var trailing = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let words = subviews[0].sizeThatFits(.unspecified)
        let record = subviews[1].sizeThatFits(.unspecified)
        let height = max(words.height, record.height)
        if let middle { return CGSize(width: max(record.width, middle + record.width / 2), height: height) }
        return CGSize(width: proposal.width ?? words.width + spacing + record.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let record = subviews[1].sizeThatFits(.unspecified)
        let recordX = trailing ? bounds.maxX - record.width : (middle.map { bounds.minX + $0 } ?? bounds.midX) - record.width / 2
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
