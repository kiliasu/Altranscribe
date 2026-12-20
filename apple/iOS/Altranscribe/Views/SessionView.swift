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
        case .translation: L("Translation")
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
    private var s = Scaled()

    init(collapse: (() -> Void)?, openCaptions: @escaping () -> Void) {
        self.collapse = collapse
        self.openCaptions = openCaptions
    }

    var body: some View {
        let record = model.activeRecord
        let translated = record?.targetLanguage != nil
        let paragraphs = Paragraphs.make(record?.segments ?? [], translated: translated)
        let blocks = Paragraphs.blocks(paragraphs, gaps: record.flatMap { model.gapStates[$0.id] } ?? [])
        ScrollView {
            LazyVStack(alignment: .leading, spacing: s.x32) {
                ForEach(blocks) { block in
                    switch block {
                    case .paragraph(let paragraph):
                        ParagraphView(paragraph: paragraph, emphasis: .session, display: translated ? display : .original,
                                      showsTime: false)
                            .transition(.opacity.combined(with: .offset(y: Space.x8)))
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
        .fadesUnderBottomBar(barHeight)
        .safeAreaBar(edge: .bottom) { SessionDeck(model: model).modifier(BarHeightReader(height: $barHeight)) }
        .onScrollPhaseChange { _, phase in userScrolling = phase == .interacting || phase == .decelerating }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.containerSize.height - geometry.contentInsets.bottom >= geometry.contentSize.height - Space.x32
        } action: { _, atBottom in
            if atBottom { following = true } else if userScrolling { following = false }
        }
        .onChange(of: record?.segments.last?.text) {
            if following { withAnimation(.smooth(duration: 0.25)) { position.scrollTo(edge: .bottom) } }
        }
        .onChange(of: record?.segments.last?.translation) {
            if following { withAnimation(.smooth(duration: 0.25)) { position.scrollTo(edge: .bottom) } }
        }
        .overlay {
            if blocks.isEmpty {
                Text(L("Listening"))
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) { jumpToLatest(visible: !following && !blocks.isEmpty) }
        .animation(.smooth(duration: 0.2), value: following)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let collapse {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: collapse) { Label(T("Collapse"), systemImage: "chevron.down") }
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
                Button(L("Discard Recording…"), systemImage: "trash", role: .destructive) { discarding = true }
            }
        }
        .alert(T("Discard this recording?"), isPresented: $discarding) {
            Button(T("Discard"), role: .destructive) { model.discard() }
            Button(L("Cancel"), role: .cancel) {}
        }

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
            .padding(.bottom, Space.x12)
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
        }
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
    private var s = Scaled()

    init(paragraph: Paragraph, emphasis: Emphasis, display: DisplayMode, showsTime: Bool, marked: String? = nil) {
        self.paragraph = paragraph; self.emphasis = emphasis; self.display = display; self.showsTime = showsTime
        self.marked = marked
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
                        .foregroundStyle(display == .both && translationLeads && paragraph.translation != nil ? .secondary : .primary)
                }
            }
            if display != .original {
                if let translation = paragraph.translation {
                    text(translation)
                        .foregroundStyle(display == .both && !translationLeads ? .secondary : .primary)
                } else if paragraph.awaitingTranslation && emphasis == .session {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(.tertiary)
                        .symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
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
                Button(action: retry) { Label(L("Retry"), systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless)
                    .frame(minWidth: Size.target, minHeight: Size.target)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(T("Offline"))
        .accessibilityValue(range)
    }

    private var range: String {
        gap.end.map { clock(gap.start) + " – " + clock($0) } ?? clock(gap.start) + " –"
    }
}
