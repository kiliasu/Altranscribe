import SwiftUI
import AltranscribeCore

/// A transcript that is still growing: a live session, or a file the queue is processing.
enum LiveState: Equatable {
    case recording, paused, finishing
    case transcribing, translating, summarizing

    init(_ stage: FileRun.Stage) {
        switch stage {
        case .transcribing: self = .transcribing
        case .translating: self = .translating
        case .summarizing: self = .summarizing
        }
    }
}

/// Rename and search can arrive together when a sidebar command opens another transcript.
/// Leaving the editor or finishing a session must not replay a search the reader already made.
struct TranscriptNavigation: Equatable {
    enum Target: Equatable { case title, line(UUID) }

    let recordID: UUID
    let highlight: String
    let editingTitle: Bool
    let growing: Bool

    func target(after previous: Self?, in record: TranscriptRecord) -> Target? {
        guard !growing else { return nil }
        if editingTitle { return .title }
        guard previous?.recordID != recordID || previous?.highlight != highlight,
              let line = SearchHighlight.firstLine(with: highlight, in: record) else { return nil }
        return .line(line)
    }
}

/// A transcript laid out for reading: one measure-limited column of timestamped lines, each followed by its translation.
///
/// A growing transcript stays on its latest line by anchoring the scroll view's bottom edge. The position
/// is settled in the same layout pass as the text, so the latest line never moves: earlier lines shift up
/// as it grows. Nothing is queued, replayed or chased with scroll requests afterwards, however many lines
/// arrive at once and whether the window is in front, behind another app, hidden or minimized.
struct TranscriptScroll<Header: View>: View {
    let record: TranscriptRecord
    var live: LiveState?
    /// Words from the sidebar's search: marked wherever the transcript has them, the first place brought into view.
    var highlight = ""
    /// The title is being edited. It is the first thing in the transcript, so the view goes to the top:
    /// chosen from a menu while reading further down, the field would otherwise open out of sight.
    var editingTitle = false
    /// Offered on the summary card while the pointer is on it.
    var summarizeAgain: (() -> Void)?
    private let reviewModel: AppModel?
    private let header: (TranscriptRecord) -> Header
    @AppStorage("transcriptTextSize") private var textSize = 15.0
    @Environment(\.appearsActive) private var appearsActive
    /// Whether the view rests on the end of a transcript that is growing, or has just stopped growing.
    /// Scrolling away by hand turns it off; reaching the end of a growing transcript turns it on.
    @State private var follow: Bool
    @State private var position = ScrollPosition()
    @State private var scrollPhase = ScrollPhase.idle
    @State private var surroundings = Surroundings()
    @State private var lastNavigation: TranscriptNavigation?

    init(record: TranscriptRecord, live: LiveState? = nil, highlight: String = "", editingTitle: Bool = false,
         summarizeAgain: (() -> Void)? = nil, reviewModel: AppModel? = nil, @ViewBuilder header: @escaping (TranscriptRecord) -> Header) {
        self.record = record; self.live = live; self.highlight = highlight; self.editingTitle = editingTitle
        self.summarizeAgain = summarizeAgain; self.header = header; self.reviewModel = reviewModel
        _follow = State(initialValue: live != nil)
    }

    private var following: Bool { live != nil && follow }

    private struct Metrics: Equatable {
        var offset: CGFloat, distance: CGFloat
        var content: CGFloat, container: CGFloat, insets: EdgeInsets
    }

    var body: some View {
        let navigation = TranscriptNavigation(recordID: record.id, highlight: highlight, editingTitle: editingTitle,
                                              growing: live != nil)
        return ScrollViewReader { reader in
            transcript
                // Changing the query, opening Rename or leaving the page cancels a pending scroll.
                .task(id: navigation) { @MainActor in
                    guard !Task.isCancelled else { return }
                    let target = navigation.target(after: lastNavigation, in: record)
                    lastNavigation = navigation
                    switch target {
                    case .title:
                        follow = false
                        position.scrollTo(edge: .top)
                    case .line(let line):
                        // Let the lazy stack register its rows before scrolling to one.
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        reader.scrollTo(line, anchor: .center)
                    case nil: break
                    }
                }
        }
    }

    /// The timestamp column: wide enough for the longest time in the transcript at the current text size, so the
    /// times start on the same edge as the title above them and the text starts on one edge of its own.
    private var stampWidth: CGFloat {
        let size = SegmentRow.stampSize(textSize)
        let hours = (record.segments.last?.start ?? 0) >= 3600
        let estimated = record.segments.contains { record.timeIsEstimated($0) }
        let width = size * ((hours ? 3.6 : 2.7) + (estimated ? 1 : 0)) + 12
        return (width / 4).rounded(.up) * 4
    }

    /// Keep markers outside the transcript text and off the translation
    /// queue. Index them once so a large transcript is still lazy.
    private var gapLocations: [UUID?: [TranscriptGap]] {
        guard let gaps = record.gaps, !gaps.isEmpty else { return [:] }
        var result: [UUID?: [TranscriptGap]] = [:]
        var cursor = record.segments.startIndex
        for gap in gaps {
            while cursor < record.segments.endIndex && record.segments[cursor].start < gap.start { cursor += 1 }
            let id = cursor == record.segments.endIndex ? nil : record.segments[cursor].id
            result[id, default: []].append(gap)
        }
        return result
    }

    private func markers(_ gaps: [TranscriptGap]) -> some View {
        ForEach(gaps, id: \.self) { gap in
            let from = timestamp(gap.start), to = timestamp(gap.end)
            let label = gap.reason == .input ? L("Input disconnected at %@", from) :
                from == to ? L("Check transcript near %@", from) : L("Check transcript from %@ to %@", from, to)
            Label(label, systemImage: gap.reason == .input ? "mic.slash" : "wifi.exclamationmark")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
    }

    private var transcript: some View {
        let stamp = stampWidth
        let locations = gapLocations
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header(record)
                if let summary = record.summary {
                    SummaryCard(summary: summary, textSize: textSize, highlight: highlight, summarizeAgain: summarizeAgain)
                        .padding(.bottom, 24)
                }
                ForEach(record.segments) { segment in
                    if let gaps = locations[segment.id] { markers(gaps) }
                    SegmentRow(segment: segment, textSize: textSize, stampWidth: stamp,
                               estimatedTime: record.timeIsEstimated(segment),
                               streaming: live != nil && appearsActive && segment.id == record.segments.last?.id,
                               current: following ? segment.id == record.segments.last?.id : nil,
                               highlight: highlight, showReview: record.status != .inProgress,
                               actions: reviewModel.map { SegmentRow.Actions(model: $0, recordID: record.id,
                                                                           replacing: record.replacementLanguage != nil) }).equatable()
                }
                if let gaps = locations[nil] { markers(gaps) }
                if record.segments.isEmpty && live == nil {
                    Text(L("No Speech"))
                        .font(.system(size: textSize))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                }
                if let live, live != .finishing {
                    ListeningIndicator(state: live, textSize: textSize, stampWidth: stamp)
                }
            }
            .frame(maxWidth: Measure.column, alignment: .leading)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .contentMargins(.top, 28, for: .scrollContent)
        .contentMargins(.bottom, 36, for: .scrollContent)
        .scrollPosition($position)
        // While the view rests on the end, the bottom edge is the fixed point for every change of size:
        // new text, a translation above the latest line, another text size, a resized window, the taller
        // bar under a finished session. Once the reader has scrolled away, the top is, so the lines
        // being read stay where they are.
        .defaultScrollAnchor(live == nil ? .top : .bottom, for: .initialOffset)
        .defaultScrollAnchor(follow ? .bottom : .top, for: .sizeChanges)
        .defaultScrollAnchor(.top, for: .alignment)
        .transaction { transaction in
            if !appearsActive { transaction.animation = nil; transaction.disablesAnimations = true }
        }
        .onScrollGeometryChange(for: Metrics.self) { geometry in
            Metrics(offset: geometry.contentOffset.y,
                    distance: geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY,
                    content: geometry.contentSize.height, container: geometry.containerSize.height, insets: geometry.contentInsets)
        } action: { old, new in
            guard live != nil || follow else { return }
            let handled = scrollPhase == .tracking || scrollPhase == .interacting || scrollPhase == .decelerating
            let resized = new.container != old.container || new.insets != old.insets
            if resized { surroundings.changed = .now }
            let layoutChanged = resized || new.content != old.content
            if new.distance < 8 {
                if !follow { follow = true }
            } else if follow, new.offset < old.offset - 0.5,
                      handled || !layoutChanged && Date.now.timeIntervalSince(surroundings.changed) > 0.5 {
                // Only the reader moves the view away from the end: with a gesture or the wheel, which
                // report a phase, or with the scroll bar or an assistive app, which move the view while
                // nothing else changes. Text that changes never does, and neither does a window that
                // resizes: its layout settles over several passes, some of which move only the position.
                follow = false
            }
            // Only a view resting exactly on the end stays there as the text grows. Bring it back when
            // it was resting a few points short.
            if follow, layoutChanged, !handled, scrollPhase != .animating, new.distance > 0.5 {
                position.scrollTo(edge: .bottom)
            }
        }
        .onScrollPhaseChange { _, phase, context in
            scrollPhase = phase
            // A gesture can end a few points short of the end, or past it and spring back short of new text.
            let geometry = context.geometry
            if phase == .idle, follow, geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY > 0.5 {
                position.scrollTo(edge: .bottom)
            }
        }
        // The initial anchor rests the last line on the window's edge, behind the bar below it.
        .onAppear { if live != nil { position.scrollTo(edge: .bottom) } }
        .onChange(of: live != nil) { _, growing in
            if growing, !follow { follow = true; position.scrollTo(edge: .bottom) }
        }
        .fadesUnderBars()
        .overlay(alignment: .bottom) {
            ZStack {
                if live != nil && !follow {
                    // The latest line can be thousands of lines away, most of them never laid out: go there at once.
                    Button { follow = true; position.scrollTo(edge: .bottom) } label: {
                        Label(L("Jump to Latest"), systemImage: "arrow.down").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .help(L("Jump to Latest"))
                    .transition(.rise)
                }
            }
            .padding(.bottom, 6)
            // Only the button moves when the reader leaves the end or returns to it; the text does not.
            .animation(Motion.content, value: live != nil && !follow)
        }
    }
}

/// When the space around a transcript last changed: its window, the bar under it, the inspector beside it.
/// A reference, so noting the time redraws nothing.
private final class Surroundings {
    var changed = Date.distantPast
}

struct SegmentRow: View, Equatable {
    let segment: TranscriptSegment
    let textSize: Double
    var stampWidth: CGFloat = 44
    /// Whether the line's time is a guess, as a file's sentences are.
    var estimatedTime = false
    var streaming = false
    var current: Bool?
    var highlight = ""
    var showReview = false
    struct Actions: Equatable {
        let model: AppModel
        let recordID: UUID
        let replacing: Bool
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.model === rhs.model && lhs.recordID == rhs.recordID && lhs.replacing == rhs.replacing
        }
    }
    var actions: Actions?

    /// A line's words: settling in as they arrive, or with the searched words marked.
    @ViewBuilder private func words(_ text: String) -> some View {
        if highlight.isEmpty { StreamingText(text, active: streaming) }
        else { Text(SearchHighlight.marked(text, highlight)) }
    }

    static func stampSize(_ textSize: Double) -> Double { max(10, textSize - 4) }

    @ViewBuilder var body: some View {
        if showReview, let actions, segment.needsAlignmentReview || (segment.canTranslateUnpaired && !actions.replacing) {
            InteractiveLine(row: self, actions: actions)
        } else {
            line { EmptyView() }
        }
    }

    private struct InteractiveLine: View {
        let row: SegmentRow
        let actions: Actions
        @State private var inside = false
        @State private var hovering = false
        @FocusState private var focused: Bool
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

        private var review: Bool { row.segment.needsAlignmentReview }
        private var translate: Bool { row.segment.canTranslateUnpaired && !actions.replacing }

        private var title: String {
            if review && translate { return L("Check translation alignment.") }
            return review ? L("Mark Reviewed") : L("Translate This Line")
        }

        private var icon: some View {
            Image(systemName: review ? "text.bubble" : "translate")
                .font(.caption).frame(width: 24, height: 20)
                .background(hovering || focused ? Color.primary.opacity(0.09) : .clear, in: .rect(cornerRadius: 5))
                .contentShape(.rect)
        }

        @ViewBuilder private var control: some View {
            if review && translate {
                Menu {
                    Button(L("Mark Reviewed")) { mark() }
                    Button(L("Translate This Line")) { request() }
                } label: { icon }
                .menuStyle(.button).menuIndicator(.hidden)
            } else {
                Button { if review { mark() } else { request() } } label: { icon }
            }
        }

        var body: some View {
            row.line {
                control.buttonStyle(.plain).foregroundStyle(.secondary)
                    .disabled(actions.model.busy)
                    .onHover { hovering = $0 }
                    .focused($focused)
                    .accessibilityLabel(title).help(title)
                    .opacity(review || inside || focused || voiceOver ? 1 : 0)
            }
            .contentShape(.rect)
            .onHover { inside = $0 }
        }

        private func mark() { actions.model.markTranslationReviewed(actions.recordID, lineID: row.segment.id) }
        private func request() { actions.model.translateUnpaired(actions.recordID, lineID: row.segment.id) }
    }

    private func line<Control: View>(@ViewBuilder control: () -> Control) -> some View {
        let once = segment.repeatsItself
        let translation = once ? nil : segment.displayedTranslation
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text((estimatedTime ? "≈ " : "") + timestamp(segment.start))
                    .font(.system(size: Self.stampSize(textSize)).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help(estimatedTime ? L("This timestamp is estimated") : L("Audio timestamp"))
                control()
            }
            .frame(width: stampWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: textSize * 0.4) {
                let source = segment.liveParagraphs(once ? segment.shown.text : segment.text)
                let target = translation.map { segment.liveParagraphs($0.text) }
                if segment.translationIsProvisional == true, segment.recoveredTranslation != nil,
                   source.contains("\n"), let target, target.contains("\n") {
                    // A disputed range still has one estimated timestamp. Keep both
                    // advancing ends in view without assigning provisional text to a neighbour.
                    HStack(alignment: .bottom, spacing: textSize * 1.2) {
                        words(source).frame(maxWidth: .infinity, alignment: .leading)
                        words(target).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.system(size: textSize))
                    .lineSpacing(textSize * 0.3)
                } else {
                    if !source.isEmpty {
                        words(source)
                            .font(.system(size: textSize))
                            .lineSpacing(textSize * 0.3)
                    }
                    if let translation, let target {
                        if translation.recovered {
                            Label(L("Unconfirmed translation (not exported)"), systemImage: "exclamationmark.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        words(target)
                            .font(.system(size: textSize))
                            .lineSpacing(textSize * 0.3)
                            .foregroundStyle(translation.recovered || segment.translationIsProvisional == true ? .tertiary : .secondary)
                    }
                }
                if let error = segment.translationError {
                    Label(error.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .transition(.rise)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SentenceEmphasis(current: current))
        }
        .padding(.vertical, textSize * 0.55)
        .animation(Motion.content, value: translation != nil || segment.translationError != nil)
    }
}

/// The line under a growing transcript that says what is producing the next line.
private struct ListeningIndicator: View {
    let state: LiveState
    let textSize: Double
    let stampWidth: CGFloat
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var symbol: String {
        switch state {
        case .paused: "pause.fill"
        case .translating: "translate"
        case .summarizing: "sparkles"
        default: "waveform"
        }
    }
    private var title: String {
        switch state {
        case .paused: L("Paused")
        case .transcribing: L("Transcribing")
        case .translating: L("Translating")
        case .summarizing: L("Summarizing")
        default: L("Listening")
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Color.clear.frame(width: stampWidth, height: 1)
            HStack(spacing: 6) {
                ActivitySymbol(name: symbol, animating: appearsActive && !reduceMotion && state != .paused,
                               pointSize: max(11, textSize - 2), side: max(16, textSize))
                Text(title)
                    .contentTransition(.opacity)
                    .lineLimit(1)
            }
            .font(.system(size: max(11, textSize - 2)))
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, textSize * 0.55)
        .animation(appearsActive && !reduceMotion ? Motion.quick : nil, value: state)
    }
}

/// Marks each place a text has the words being searched for. It finds them the way the sidebar's search
/// finds a transcript: without regard to case, accents or character width.
enum SearchHighlight {
    static func marked(_ text: String, _ words: String) -> AttributedString {
        var marked = AttributedString(text)
        for range in ranges(of: words, in: text) {
            if let place = Range(range, in: marked) { marked[place].backgroundColor = .yellow.opacity(0.45) }
        }
        return marked
    }
    static func ranges(of words: String, in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = [], start = text.startIndex
        while !words.isEmpty, start < text.endIndex,
              let range = text[start...].localizedStandardRange(of: words), !range.isEmpty {
            ranges.append(range); start = range.upperBound
        }
        return ranges
    }
    static func firstLine(with words: String, in record: TranscriptRecord) -> UUID? {
        guard !words.isEmpty else { return nil }
        return record.segments.first { $0.matches(words) }?.id
    }
}

struct SummaryCard: View {
    let summary: String
    let textSize: Double
    var highlight = ""
    var summarizeAgain: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("Summary"), systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let summarizeAgain {
                    Button(action: summarizeAgain) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(L("Summarize Again"))
                        .accessibilityLabel(L("Summarize Again"))
                        .opacity(hovering ? 1 : 0)
                        .animation(Motion.quick, value: hovering)
                }
            }
            Text(SearchHighlight.marked(summary, highlight))
                .font(.system(size: textSize))
                .lineSpacing(textSize * 0.3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        // Content layer: a standard fill in the grouped radius, no outline.
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
        .onHover { hovering = $0 }
    }
}

extension AppModel {
    /// The app is at work on this transcript, so what it lacks may still arrive: a session being captured or finished,
    /// the file the queue is on, or a text task. A session's transcript stays the active one after its end, also while
    /// the next one is prepared.
    func isWorking(on id: UUID) -> Bool {
        id == postProcessingID || id == fileRun?.recordID || ((isCapturing || phase == .finishing) && id == activeRecordID)
    }
}

/// The title at the top of a transcript, over one quiet line: when it was made and how long it is. Double-click the
/// title, or choose Rename, to edit it in place. The other facts are in the Info popover. A live session's header
/// is its title alone; the bar below has its time.
struct RecordHeader: View {
    @Bindable var model: AppModel
    let record: TranscriptRecord
    var compact = false
    @State private var draft = ""
    @State private var originalFolder: URL?
    @FocusState private var editing: Bool

    private struct RecoveryCheck: Equatable {
        let id: UUID
        let busy: Bool
        let duration: Double?
    }

    private var renaming: Bool { model.renamingRecordID == record.id }
    private var working: Bool { model.isWorking(on: record.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if renaming {
                    TextField(L("Title"), text: $draft)
                        .textFieldStyle(.plain)
                        .focused($editing)
                        .onSubmit(commit)
                        .onExitCommand { model.renamingRecordID = nil }
                        .task {
                            draft = record.title
                            // Request focus once the editor is mounted, including on a newly opened page.
                            await Task.yield()
                            guard !Task.isCancelled, renaming else { return }
                            editing = true
                        }
                        .onChange(of: editing) { _, focused in if !focused { commit() } }
                } else {
                    Text(record.title)
                        .contentTransition(.opacity)
                        .onTapGesture(count: 2) { if !model.busy { model.renamingRecordID = record.id } }
                }
            }
            .font(compact ? .title2.weight(.semibold) : .largeTitle.weight(.bold))
            // A large title's first stroke starts inside its box: line the stroke up with the edge below.
            .padding(.leading, compact ? -0.5 : -1.5)
            if !compact {
                FlowLayout(spacing: 10, lineSpacing: 4) {
                    facts
                    if record.status == .interrupted || record.status == .failed {
                        Label(record.status.title, systemImage: "exclamationmark.triangle.fill")
                            .labelStyle(StatusTagStyle())
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(nsColor: record.status == .failed ? .systemRed : .systemOrange))
                    }
                }
            }
            if let originalFolder {
                HStack {
                    Label(L("A recovery copy of the original was kept."), systemImage: "doc.on.doc")
                        .foregroundStyle(.secondary)
                    Button(L("Show in Finder")) { model.showInFinder([originalFolder]) }
                }
                .font(.callout)
            }
            if record.needsAlignmentReview {
                HStack {
                    Label(L("Check translation alignment."), systemImage: "text.bubble")
                        .foregroundStyle(.secondary)
                        .help(L("Some input and translation boundaries could not be matched."))
                    let multiple = record.segments.lazy.filter(\.needsAlignmentReview).prefix(2).count > 1
                    Button(multiple ? L("Mark All Reviewed") : L("Mark Reviewed")) { model.markTranslationReviewed(record.id) }
                        .disabled(model.busy)
                }
                .font(.callout)
            }
            let message = record.retryMessage
            let summaryFailure = record.error?.context == "Summary failed: " && message != nil
            // While the app works on this transcript, nothing in it counts as missing yet.
            if let message, !working {
                HStack {
                    let detail = summaryFailure ? record.error?.text : nil
                    let title = summaryFailure && record.retryableTextGaps == .summary ? detail ?? message : message
                    Label(title, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(detail ?? message)
                    Spacer(minLength: 8)
                    Button(L("Retry Text Tasks")) { model.retryTextTasks(record.id) }.disabled(model.busy)
                }
                .font(.callout)
            }
            if let error = record.error, !summaryFailure {
                Label(error.text, systemImage: "exclamationmark.bubble")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: .rect(cornerRadius: Radius.group))
                    .padding(.top, 4)
                    .transition(.rise)
            }
        }
        .padding(.bottom, 24)
        .task(id: RecoveryCheck(id: record.id, busy: model.busy || renaming, duration: record.recordingDuration)) {
            guard !model.busy, !renaming else { return }
            originalFolder = model.store.recoveryFolder(for: record.id)
        }
        // A generated title, a new status, a notice or an error settle in like other content; renaming itself stays immediate.
        .animation(Motion.content, value: record.title)
        .animation(Motion.content, value: record.status)
        .animation(Motion.content, value: working)
        .animation(Motion.content, value: record.error)
    }

    /// When and how long: two facts of one rank on one line, the one place they are joined by a dot.
    private var facts: some View {
        Text(Localization.date(record.createdAt) + (record.duration > 0 ? " · " + durationText(record.duration) : ""))
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func commit() {
        guard renaming else { return }
        model.renamingRecordID = nil
        if draft != record.title { model.renameRecord(record.id, title: draft) }
    }
}

/// A saved transcript, read in the detail column.
struct TranscriptPage: View {
    @Bindable var model: AppModel
    let record: TranscriptRecord
    @State private var infoClosedAt = Date.distantPast

    private var live: LiveState? {
        if let run = model.fileRun, run.recordID == record.id { return LiveState(run.stage) }
        guard record.id == model.activeRecordID else { return nil }
        switch model.phase {
        case .recording: return .recording
        case .paused: return .paused
        case .finishing: return record.source == .file ? nil : .finishing
        default: return nil
        }
    }

    var body: some View {
        TranscriptScroll(record: record, live: live, highlight: model.search, editingTitle: model.renamingRecordID == record.id,
                         summarizeAgain: model.busy || live != nil ? nil : { model.postProcess(record, summary: true) },
                         reviewModel: model) { record in
            RecordHeader(model: model, record: record)
        }
        // A title left in editing must not still be when the person comes back to this transcript.
        .onDisappear { if model.renamingRecordID == record.id { model.renamingRecordID = nil } }
        .navigationTitle(record.title)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItemGroup {
                Button { model.copy(record) } label: { Label(L("Copy"), systemImage: "doc.on.doc") }
                    .help(L("Copy Transcript"))
                Menu {
                    ForEach(ExportFormat.allCases) { format in
                        Button(format.title + "…") { model.export(record, format: format) }
                    }
                } label: {
                    Label(L("Export"), systemImage: "square.and.arrow.up")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help(L("Export"))
            }
            ToolbarItem {
                Menu {
                    RecordActions(model: model, record: record, includesSharing: false)
                } label: {
                    Label(L("More"), systemImage: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help(L("More"))
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button {
                    // A click on the button first closes the open popover as a click outside it; it must not open it again.
                    if model.showsInfo { model.showsInfo = false }
                    else if Date.now.timeIntervalSince(infoClosedAt) > 0.3 { model.showsInfo = true }
                } label: { Label(L("Info"), systemImage: "info.circle") }
                    .help(L("Info") + " ⌘I")
                    .popover(isPresented: $model.showsInfo, arrowEdge: .bottom) { RecordInfo(model: model, record: record) }
                    .onChange(of: model.showsInfo) { _, shown in if !shown { infoClosedAt = .now } }
            }
        }
    }
}

/// A saved transcript's facts, in the popover of the toolbar's Info button.
private struct RecordInfo: View {
    let model: AppModel
    let record: TranscriptRecord

    var body: some View {
        Form {
            Section {
                LabeledContent(L("Created"), value: Localization.date(record.createdAt))
                if record.duration > 0 { LabeledContent(L("Duration"), value: durationText(record.duration)) }
                LabeledContent(L("Source"), value: record.source.title)
                LabeledContent(L("Language"), value: spokenLanguage + (record.targetLanguage.map { " → " + languageName($0) } ?? ""))
                LabeledContent(L("Model"), value: AppSettings.speechModelDisplayName(record.speechModel))
                if record.status != .completed { LabeledContent(L("Status"), value: record.status.title) }
                if record.hasManagedRecording {
                    FileRow(title: L("Recording"), url: model.paths.recording(record)).disabled(model.busy)
                }
                if let path = record.sourcePath {
                    FileRow(title: L("File"), url: URL(fileURLWithPath: path))
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The language that was spoken; Apple's transcriber also keeps its region.
    private var spokenLanguage: String {
        if let locale = AppSettings.appleSpeechLocale(of: record.speechModel),
           let name = InterfaceLanguage.current.locale.localizedString(forIdentifier: locale) { return name }
        return languageName(record.language)
    }
}

/// A status after a line of facts: its mark close to its word.
private struct StatusTagStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}
