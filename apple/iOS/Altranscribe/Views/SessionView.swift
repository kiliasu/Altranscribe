import SwiftUI
import AltranscribeCore

/// What a transcript with a translation shows.
enum DisplayMode: String, CaseIterable, Identifiable {
    case both, original, translation
    var id: String { rawValue }
    var title: String {
        switch self {
        case .both: T("Original and Translation")
        case .original: T("Original")
        case .translation: T("Translation")
        }
    }
}

/// The running session, focused: its words large enough to read at a glance, and below them the time, Stop where
/// Record was, and Pause. It follows the newest words until the reader scrolls away.
struct SessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.layoutMetrics) private var metrics
    /// Collapses the screen into the session bar; nil where the session fills the detail of a wide window.
    let collapse: (() -> Void)?
    /// Shows the session as captions, presented by the root so they outlast a turn of the phone.
    let openCaptions: () -> Void
    @AppStorage("display") private var display = DisplayMode.both
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var following = true
    @State private var userScrolling = false
    @State private var discarding = false
    @State private var barHeight: CGFloat = .zero
    @State private var paragraphs = Paragraphs.Cache()
    /// The paragraph VoiceOver is on: reading back an earlier one stops the page following the newest words.
    @AccessibilityFocusState private var focused: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var s = Scaled()

    init(collapse: (() -> Void)?, openCaptions: @escaping () -> Void) {
        self.collapse = collapse
        self.openCaptions = openCaptions
    }

    var body: some View {
        let record = model.activeRecord
        let translated = record?.targetLanguage != nil
        let blocks = paragraphs.blocks(record?.segments ?? [], translated: translated,
                                       gaps: record.flatMap { model.gapStates[$0.id] } ?? [])
        ScrollView {
            LazyVStack(alignment: .leading, spacing: s.x32) {
                ForEach(blocks) { block in
                    switch block {
                    case .paragraph(let paragraph):
                        ParagraphView(paragraph: paragraph, emphasis: .session, display: translated ? display : .original,
                                      showsTime: false, waits: model.phase == .recording && !model.translationOffline,
                                      languages: (record?.language, record?.targetLanguage))
                            .accessibilityFocused($focused, equals: paragraph.id)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: Space.x8)))
                    case .gap(let gap):
                        GapRow(gap: gap, retry: nil)
                    }
                }
            }
            .frame(maxWidth: metrics.textWidth(s.sessionMeasure), alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, metrics.margin)
            .padding(.top, s.x8)
            .padding(.bottom, s.x24)
            .animation(.smooth(duration: 0.25), value: blocks.count)
        }
        .scrollPosition($position)
        .fadesUnderBottomBar(barHeight, title: true)
        // The words fade under the bars rather than meeting a line.
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .bottom) { SessionDeck(model: model).modifier(BarHeightReader(height: $barHeight)) }
        .onScrollPhaseChange { _, phase in userScrolling = phase == .interacting || phase == .decelerating }
        .onScrollGeometryChange(for: ScrollPlace.self) { geometry in
            // The container is the page less its bars: what it shows ends at the top bar's edge plus its height.
            ScrollPlace(offset: geometry.contentOffset.y, height: geometry.contentSize.height, frame: geometry.containerSize,
                        atBottom: geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height
                        >= geometry.contentSize.height - Space.x32)
        } action: { old, new in
            // A move up the page that the page didn't make — a finger, or VoiceOver's scroll — leaves the newest words.
            // The text laid out again, as when captions close or the phone turns, moves the page too, but changes its
            // height or the page's size.
            let relaidOut = abs(new.height - old.height) >= 1 || new.frame != old.frame
            let movedUp = new.offset < old.offset - Space.x8 && !relaidOut
            if new.atBottom {
                following = true
            } else if userScrolling || movedUp {
                following = false
            } else if following && relaidOut {
                // Another text size or a turn of the phone keeps the newest words in view.
                followNewest()
            }
        }
        .onChange(of: focused) { _, paragraph in
            if let paragraph, paragraph != blocks.last?.paragraphID { following = false }
        }
        .onChange(of: record?.segments.last?.text) { followNewest() }
        .onChange(of: record?.segments.last?.translation) { followNewest() }
        .overlay {
            if blocks.isEmpty {
                Text(L("Listening"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) { jumpToLatest(visible: !following && !blocks.isEmpty) }
        .animation(.smooth(duration: 0.2), value: following)
        .navigationTitle(model.sessionChain?.titles.first ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Who does the session's work, and with which models: the page's title and subtitle, drawn here rather than
            // by the bar, which would cut the LLM's model off on an upright phone and have VoiceOver read the arrows.
            if let chain = model.sessionChain {
                ToolbarItem(placement: .title) { ChainTitle(chain: chain) }
                // As large as a bar's words get, which the least room for a name's beginning goes by too.
                if chain.namesModels {
                    ToolbarItem(placement: .subtitle) { ChainModels(chain: chain).dynamicTypeSize(...DynamicTypeSize.xxxLarge) }
                }
            }
            if let collapse {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: collapse) { Label(T("Collapse"), systemImage: "chevron.down") }
                        .keyboardShortcut(.cancelAction)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: openCaptions) { Label(T("Captions"), systemImage: "captions.bubble") }
            }
            ToolbarOverflowMenu {
                if translated {
                    Picker(T("Display"), selection: $display) {
                        ForEach(DisplayMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
                Button(T("Discard Recording…"), systemImage: "trash", role: .destructive) { discarding = true }
            }
        }
        .alert(T("Discard this recording?"), isPresented: $discarding) {
            Button(T("Discard"), role: .destructive) { model.discard() }
            Button(L("Cancel"), role: .cancel) {}
        }
        .accessibilityAction(.escape) { collapse?() }
    }

    private struct ScrollPlace: Equatable {
        let offset: CGFloat
        let height: CGFloat
        let frame: CGSize
        let atBottom: Bool
    }

    private func followNewest() {
        guard following else { return }
        if reduceMotion { position.scrollTo(edge: .bottom) } else { withAnimation(.smooth(duration: 0.25)) { position.scrollTo(edge: .bottom) } }
    }

    @ViewBuilder private func jumpToLatest(visible: Bool) -> some View {
        if visible {
            Button {
                following = true
                withAnimation(.smooth) { position.scrollTo(edge: .bottom) }
            } label: {
                Label(L("Jump to Latest"), systemImage: "arrow.down")
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .frame(width: Size.glassLabel, height: Size.glassLabel)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .frame(minWidth: Size.target, minHeight: Size.target)
            .padding(.trailing, metrics.margin)
            // Above the time, Stop and Pause, never over them.
            .padding(.bottom, barHeight + Space.x12)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.85)))
        }
    }
}

/// The session page's title: the chain of who does its work, in the bar's own type, which is smaller over a second line.
/// Short of room the words get a little smaller, then the language goes, as in the capsule beside Record.
private struct ChainTitle: View {
    let chain: ModelChain

    private struct Form: Hashable { let words: String, step: CGFloat }
    private var forms: [Form] { chain.titles.flatMap { words in Fit.steps.map { Form(words: words, step: $0) } } }

    var body: some View {
        let font = chain.namesModels ? Font.subheadline.weight(.semibold) : .headline
        LeadingInRoom {
            ViewThatFits(in: .horizontal) {
                ForEach(forms, id: \.self) { Text($0.words).font(font.scaled(by: $0.step)) }
            }
        }
        .lineLimit(1)
        // As large as a bar's words get.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // Said with the models' names, which the bar would have VoiceOver come to after its buttons.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chain.spoken)
        .accessibilityValue(chain.namesModels ? chain.models.joined(separator: ", ") : "")
        .accessibilityAddTraits(.isHeader)
        .accessibilityShowsLargeContentViewer { Text(chain.titles[0]) }
    }
}

/// Under it the models themselves, by their makers' names. Short of room the LLM's stays whole — it is what the title
/// can't say — and the speech model's is cut short, or goes once too little of it would be left to tell it by.
private struct ChainModels: View {
    let chain: ModelChain
    private var s = Scaled()

    init(chain: ModelChain) { self.chain = chain }

    /// What is left of what stands before the LLM's name: the speech model's and the arrow, or the arrow, or neither.
    private enum Before { case whole, cut, arrow, nothing }

    var body: some View {
        LeadingInRoom {
            ViewThatFits(in: .horizontal) {
                names(.whole).font(.caption)
                names(.whole).font(.caption2)
                names(.cut).font(.caption2)
                names(.arrow).font(.caption2)
                names(.nothing).font(.caption2)
            }
        }
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .accessibilityHidden(true)
        .accessibilityShowsLargeContentViewer { Text(chain.models.joined(separator: ", ")) }
    }

    private func names(_ before: Before) -> some View {
        HStack(spacing: Space.x4) {
            if chain.models.count > 1 {
                switch before {
                case .whole: Text(chain.models[0])
                case .cut: Text(chain.models[0]).truncationMode(.tail).frame(idealWidth: s.cutName)
                case .arrow, .nothing: EmptyView()
                }
                if before != .nothing { Text(verbatim: "→").fixedSize() }
            }
            Text(chain.models.last ?? "").layoutPriority(1)
        }
    }
}

/// As wide as what it holds would like to be, or as the room it gets, and then from its leading edge: words made shorter
/// to fit the bar would otherwise stand in the middle of their room, off the line above or below them.
private struct LeadingInRoom: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let held = subviews.first else { return .zero }
        let ideal = held.sizeThatFits(.unspecified)
        guard let room = proposal.width, room < ideal.width else { return ideal }
        return CGSize(width: room, height: held.sizeThatFits(proposal).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(bounds.size))
    }
}

/// The bottom of the session screen: the time leading, Stop in the middle where Record was, Pause trailing.
struct SessionDeck: View {
    let model: AppModel
    @Environment(\.layoutMetrics) private var metrics
    private var s = Scaled()

    init(model: AppModel) { self.model = model }

    var body: some View {
        DeckLayout(spacing: Space.x12) {
            SessionStatus(model: model)
            RecordButton(kind: .large, model: model)
            PauseButton(model: model)
        }
        .frame(maxWidth: metrics.textWidth(s.sessionMeasure))
        .padding(.horizontal, metrics.margin)
        .padding(.top, Space.x12)
        .padding(.bottom, Space.x8)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// The status, Record and Pause on one line: Record in the middle while the status fits beside it, moved along
/// when large type or an hour-long clock needs the room, so the time never breaks over two lines.
private struct DeckLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let natural = sizes.reduce(.zero) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: proposal.width ?? natural, height: sizes.map(\.height).max() ?? .zero)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let status = subviews[0].sizeThatFits(.unspecified)
        let record = subviews[1].sizeThatFits(.unspecified)
        let pause = subviews[2].sizeThatFits(.unspecified)
        let centred = bounds.midX - record.width / 2
        let furthest = bounds.maxX - pause.width - spacing - record.width
        let recordX = max(centred, min(bounds.minX + status.width + spacing, furthest))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: max(.zero, recordX - spacing - bounds.minX), height: nil))
        subviews[1].place(at: CGPoint(x: recordX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

/// Behind words found by a search, while they are marked.
private let markStrength = Emphasis.mark

/// One paragraph: on the session screen the translation leads in large type; on a transcript page the original
/// leads and the translation follows in grey.
struct ParagraphView: View {
    enum Emphasis { case session, reading }
    let paragraph: Paragraph
    let emphasis: Emphasis
    let display: DisplayMode
    let showsTime: Bool
    /// Words to mark for a moment: the page was opened from a search for them.
    var marked: String?
    /// Whether a translation is on its way while the session listens: not while paused, or with the service away.
    var waits = true
    /// The languages of the words and of their translation, which lines are broken and set by.
    var languages: (original: String?, translation: String?) = (nil, nil)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var s = Scaled()

    init(paragraph: Paragraph, emphasis: Emphasis, display: DisplayMode, showsTime: Bool, marked: String? = nil,
         waits: Bool = true, languages: (original: String?, translation: String?) = (nil, nil)) {
        self.paragraph = paragraph; self.emphasis = emphasis; self.display = display; self.showsTime = showsTime
        self.marked = marked; self.waits = waits; self.languages = languages
    }

    /// The text with every place the marked words are found highlighted, as Find on a page does.
    private func text(_ string: String) -> Text {
        guard let marked, !marked.isEmpty else { return Text(string) }
        var attributed = AttributedString(string)
        var rest = string.startIndex..<string.endIndex
        while let found = string.range(of: marked, options: RowInfo.searchOptions, range: rest) {
            if let range = Range(found, in: attributed) { attributed[range].backgroundColor = Color.yellow.opacity(markStrength) }
            rest = found.upperBound..<string.endIndex
        }
        return Text(attributed)
    }

    var body: some View {
        let font: Font = emphasis == .session ? .title3 : .body
        // While listening and when reading back alike, the translation leads and the original sits above it in grey.
        let translationLeads = true
        VStack(alignment: .leading, spacing: emphasis == .session ? s.x12 : s.x8) {
            VStack(alignment: .leading, spacing: s.x4) {
                if showsTime {
                    Text(clock(paragraph.start))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if display != .translation || paragraph.translation == nil {
                    text(paragraph.original)
                        .typeset(languages.original)
                        .foregroundStyle(display == .both && translationLeads && paragraph.translation != nil ? .secondary : .primary)
                }
            }
            if display != .original {
                if let translation = paragraph.translation {
                    text(translation)
                        .typeset(languages.translation)
                        .foregroundStyle(display == .both && !translationLeads ? .secondary : .primary)
                } else if paragraph.awaitingTranslation && emphasis == .session && waits {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.tertiary)
                        .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: !reduceMotion)
                        .accessibilityHidden(true)
                }
            }
        }
        .font(font)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Lines broken and set as a language sets them — Chinese between words rather than between any two characters,
    /// whatever language the app is in. Text in a language not known is set as the app's.
    @ViewBuilder func typeset(_ code: String?) -> some View {
        if let code, code != "auto", !code.isEmpty {
            typesettingLanguage(Locale.Language(identifier: code == "zh" ? "zh-Hans" : code))
        } else {
            self
        }
    }
}

/// A stretch heard without a connection, at its place in the text: its time range, and how its text is coming.
struct GapRow: View {
    let gap: AppModel.GapState
    let retry: (() -> Void)?

    var body: some View {
        HStack(spacing: Space.x8) {
            Image(systemName: "wifi.slash")
            Text(range).monospacedDigit()
            if gap.filling {
                ProgressView().controlSize(.small)
            } else if gap.failed, let retry {
                Button(action: retry) {
                    Label(L("Retry"), systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: Size.target, minHeight: Size.target)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(T("Offline"))
        .accessibilityValue(gap.filling ? range + ", " + L("Transcribing") : range)
        .accessibilityActions {
            if gap.failed, !gap.filling, let retry { Button(L("Retry"), action: retry) }
        }
    }

    private var range: String {
        gap.end.map { clock(gap.start) + " – " + clock($0) } ?? clock(gap.start) + " –"
    }
}
