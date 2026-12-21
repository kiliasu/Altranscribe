import SwiftUI
import AltranscribeCore

/// What sits at the bottom of a page the library isn't beside.
enum PageBottom: Equatable { case none, record, sessionBar }

/// A finished transcript, for reading and sharing: its title and date, then paragraphs; times only when asked for.
struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.layoutMetrics) private var metrics
    let id: UUID
    let bottom: PageBottom
    let start: () -> Void
    let openSession: () -> Void
    let close: () -> Void
    let namespace: Namespace.ID
    /// Opens the transcript's Info, presented by the root like every sheet.
    var showInfo: () -> Void = {}
    /// A sheet covers the page, so its bottom control steps back rather than show through the glass.
    var covered = false
    /// Opened from search results: where the words are, to go to and mark for a moment; then handed back.
    var reveal: SearchReveal?
    var revealed: () -> Void = {}
    /// Whether the page's own rename or delete dialog is up, so the menu bar waits.
    var dialogUp: Binding<Bool> = .constant(false)
    /// Delete Transcript… from the menu bar, each time it is chosen.
    var deleteRequests = 0

    @AppStorage("display") private var display = DisplayMode.both
    @AppStorage("timestamps") private var timestamps = false
    @State private var headerHidden = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var deleting = false
    @State private var barHeight: CGFloat = .zero
    /// The paragraph holding the words searched for, and the words, while they are marked.
    @State private var marked: (block: TextBlock.ID, words: String)?
    @State private var paragraphs = Paragraphs.Cache()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var s = Scaled()

    init(id: UUID, bottom: PageBottom, start: @escaping () -> Void, openSession: @escaping () -> Void,
         close: @escaping () -> Void, namespace: Namespace.ID, showInfo: @escaping () -> Void = {}, covered: Bool = false,
         reveal: SearchReveal? = nil, revealed: @escaping () -> Void = {}, dialogUp: Binding<Bool> = .constant(false),
         deleteRequests: Int = 0) {
        self.id = id; self.bottom = bottom; self.start = start; self.openSession = openSession
        self.close = close; self.namespace = namespace; self.showInfo = showInfo; self.covered = covered
        self.reveal = reveal; self.revealed = revealed; self.dialogUp = dialogUp; self.deleteRequests = deleteRequests
    }

    private var record: TranscriptRecord? { model.records.first { $0.id == id } }

    var body: some View {
        Group { if let record { content(record) } }
            .onChange(of: deleteRequests) { deleting = true }
            .onChange(of: renaming || deleting) { _, up in dialogUp.wrappedValue = up }
            .onDisappear { dialogUp.wrappedValue = false }
    }

    private func content(_ record: TranscriptRecord) -> some View {
        let translated = record.segments.contains { $0.translation?.isEmpty == false }
        // Made again only when this transcript's lines change, not each time another's do.
        let blocks = paragraphs.blocks(record.segments, translated: translated, gaps: model.gapStates[id] ?? [])
        return ScrollViewReader { proxy in ScrollView {
            LazyVStack(alignment: .leading, spacing: s.x24) {
                header(record)
                // What went wrong, under the title rather than after hours of text: said where it is seen at once.
                if let error = record.error {
                    if model.canTranscribeAgain(record) {
                        ProblemRow(text: T(error), action: (T("Transcribe Again"), { model.transcribeAgain(id) }))
                    } else if error.context == "Summary failed: " {
                        ProblemRow(text: T(error), action: (L("Summarize"), { summarize(record) }))
                    } else {
                        ProblemRow(text: T(error))
                    }
                }
                // Into another language: how far it has come; the translation it had stays until it is done.
                if let progress = model.retranslating[id] {
                    // Held at a line while the connection is away, and said so; spoken as the line it is at. It can
                    // be cancelled, keeping the translation it had.
                    let done = String(progress.done), line = String(min(progress.done + 1, progress.total))
                    let total = String(progress.total)
                    ProgressRow(text: progress.waitsForNetwork ? T("Waiting for network %@/%@", done, total)
                                                               : T("Translating %@/%@", done, total),
                                spoken: progress.waitsForNetwork ? T("Waiting for network at line %@ of %@", line, total)
                                                                 : T("Translating line %@ of %@", line, total),
                                action: (L("Cancel"), { model.stopTranslation(id) }))
                } else if AppModel.failedTranslation(record), model.activeRecordID != id, !model.sendsTranslations(id),
                   model.fileJobs[id] == nil {
                    ProblemRow(text: translationProblem(record), action: (T("Complete Translation"), { completeTranslation(record) }))
                }
                if model.summarizing.contains(id) || record.summary?.isEmpty == false {
                    SummaryCard(summary: model.summarizing.contains(id) ? nil : record.summary)
                }
                ForEach(blocks) { block in
                    switch block {
                    case .paragraph(let paragraph):
                        ParagraphView(paragraph: paragraph, emphasis: .reading, display: translated ? display : .original,
                                      showsTime: timestamps,
                                      marked: marked?.block == block.id ? marked?.words : nil,
                                      languages: (record.language, record.targetLanguage))
                    case .gap(let gap):
                        GapRow(gap: gap) { Task { await model.transcribeGaps(of: id) } }
                    }
                }
            }
            .frame(maxWidth: metrics.textWidth(s.measure), alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, metrics.margin)
            .padding(.top, s.x8)
            .padding(.bottom, s.x24)
        }
        .fadesUnderBottomBar(bottom == .none ? .zero : barHeight)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .safeAreaBar(edge: .bottom) {
            Group {
                switch bottom {
                case .record: SmallRecord(model: model, start: start)
                case .sessionBar: SessionBar(model: model, open: openSession, namespace: namespace)
                case .none: EmptyView()
                }
            }
            .modifier(BarHeightReader(height: $barHeight))
            // Under a sheet the red would show through its glass.
            .opacity(covered ? .zero : 1)
            .animation(.smooth(duration: 0.2), value: covered)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > Space.x44
        } action: { _, hidden in headerHidden = hidden }
        .task(id: reveal) {
            guard let reveal, reveal.record == id else { return }
            // The paragraph that holds the line; the page's top when the title or the summary held the words.
            guard let segment = reveal.segment, let at = record.segments.firstIndex(where: { $0.id == segment }) else { return }
            let starts = Dictionary(record.segments.indices.map { (record.segments[$0].id, $0) }, uniquingKeysWith: { a, _ in a })
            guard let block = blocks.last(where: { block in
                if case .paragraph(let paragraph) = block, let first = starts[paragraph.id] { return first <= at }
                return false
            }) else { return }
            try? await Task.sleep(for: .milliseconds(300))
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { proxy.scrollTo(block.id, anchor: .center) }
            marked = (block.id, reveal.query)
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.4)) { marked = nil }
            // Handed back once marked. A page that goes before keeps it; the library's next pick replaces it.
            revealed()
        }
        }
        .overlay {
            if blocks.isEmpty && record.error == nil {
                if let job = model.fileJobs[id] {
                    // A file on its way: its first text comes with the first part transcribed. One waiting its turn
                    // shows nothing yet; its ring says where it stands.
                    if job.running { ProgressView() }
                } else {
                    Text(L("No Speech"))
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
        .navigationTitle(headerHidden ? record.shownTitle : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { ShareMenu(record: record) }
            ToolbarOverflowMenu {
                if translated {
                    Picker(T("Display"), selection: $display) {
                        ForEach(DisplayMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
                Toggle(T("Timestamps"), systemImage: "clock", isOn: $timestamps)
                if model.fileJobs[id] != nil {
                    Button(L("Cancel"), systemImage: "xmark", role: .destructive) { model.cancelFile(id) }
                } else {
                    Button(record.summary?.isEmpty == false ? L("Summarize Again") : L("Summarize"), systemImage: "text.append") {
                        summarize(record)
                    }
                        .disabled(record.segments.isEmpty || model.summarizing.contains(id) || model.activeRecordID == id)
                    TranslateToMenu(id: id, current: record.targetLanguage, source: record.language)
                    if AppModel.missesTranslations(record) && model.activeRecordID != id {
                        Button(T("Complete Translation"), systemImage: "translate") { completeTranslation(record) }
                            .disabled(model.translating.contains(id))
                    }
                    if model.canTranscribeAgain(record) {
                        Button(T("Transcribe Again"), systemImage: "arrow.clockwise") { model.transcribeAgain(id) }
                    }
                }
                Button(L("Info"), systemImage: "info.circle", action: showInfo)
                Button(L("Rename…"), systemImage: "pencil") { renameText = record.shownTitle; renaming = true }
                Button(L("Delete Transcript…"), systemImage: "trash", role: .destructive) { deleting = true }
            }
        }
        .alert(T("Rename"), isPresented: $renaming) {
            TextField(L("Title"), text: $renameText)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Done")) { model.rename(record.id, title: renameText) }
        }
        // Asked from the overflow menu, which has no button to point at once it closes: an alert, centred.
        .alert(L("Delete this transcript?"), isPresented: $deleting) {
            Button(L("Delete"), role: .destructive) {
                close()
                model.delete(record.id)
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(deletedNote(count: 1, recording: record.hasRecording == true))
        }
    }

    private func summarize(_ record: TranscriptRecord) {
        guard !model.needsTextKey else { model.requestKey(then: .summarize(record.id)); return }
        Task { await model.summarize(record.id) }
    }

    /// Lines left untranslated once nothing is being tried for them any more, with the reason the first of them gave.
    private func translationProblem(_ record: TranscriptRecord) -> String {
        let failed = record.segments.first { $0.translationError != nil && $0.translation?.isEmpty != false }
        guard let reason = failed?.translationError.map(T), !reason.isEmpty else { return T("Some lines weren't translated") }
        return T("Some lines weren't translated: %@", reason)
    }

    private func completeTranslation(_ record: TranscriptRecord) {
        guard !model.needsTextKey else { model.requestKey(then: .translate(record.id)); return }
        Task { await model.completeTranslation(record.id) }
    }

    private func header(_ record: TranscriptRecord) -> some View {
        VStack(alignment: .leading, spacing: s.x4) {
            Text(record.shownTitle)
                .font(.title2.bold())
                .textSelection(.enabled)
            // The date and the length on one line while they fit, one under the other at large sizes.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                    Text(fullDate(record.createdAt)).lineLimit(1)
                    Spacer(minLength: .zero)
                    length(record)
                }
                VStack(alignment: .leading, spacing: s.x4) {
                    Text(fullDate(record.createdAt))
                    length(record)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func length(_ record: TranscriptRecord) -> some View {
        if let job = model.fileJobs[id] {
            ProgressRing(value: job.progress, active: job.running,
                         indeterminate: job.copying || (job.running && job.indeterminate))
        } else if record.duration >= 1 {
            Text(clock(record.duration)).monospacedDigit().lineLimit(1)
                .accessibilityLabel(spokenLength(record.duration))
        }
    }

}

/// A transcript's summary above its text, or a spinner while it is written.
struct SummaryCard: View {
    let summary: String?
    private var s = Scaled()

    init(summary: String?) { self.summary = summary }

    var body: some View {
        VStack(alignment: .leading, spacing: s.x12) {
            HStack(spacing: Space.x8) {
                Text(L("Summary"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if summary == nil { ProgressView().controlSize(.small) }
            }
            if let summary {
                VStack(alignment: .leading, spacing: s.x8) {
                    ForEach(Array(SummaryLine.lines(of: summary).enumerated()), id: \.offset) { _, line in
                        switch line {
                        case .heading(let text):
                            Text(SummaryLine.formatted(text)).font(.headline)
                        case .point(let text):
                            HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                                Text(verbatim: "•").foregroundStyle(.secondary)
                                Text(SummaryLine.formatted(text))
                            }
                        case .text(let text):
                            Text(SummaryLine.formatted(text))
                        }
                    }
                }
                .font(.body)
                .textSelection(.enabled)
            }
        }
        .padding(s.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Radius.card, style: .continuous))
        // Its heading on its own, for the rotor, and its points read one by one.
        .accessibilityElement(children: .contain)
    }
}

/// A line of a model's summary: a heading, a point of a list, or a sentence. Models write Markdown; the card sets it.
enum SummaryLine: Equatable {
    case heading(String), point(String), text(String)

    static func lines(of summary: String) -> [SummaryLine] {
        summary.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if line.hasPrefix("#") { return .heading(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)) }
            for marker in ["- ", "* ", "• ", "· "] where line.hasPrefix(marker) {
                return .point(String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces))
            }
            if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
               line[line.index(after: dot)...].hasPrefix(" ") {
                return .point(String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces))
            }
            return .text(line)
        }
    }

    /// Bold, italics and code inside a line.
    static func formatted(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// A problem at the point it happened, in one sentence.
/// A transcript on its way into another language: how far it has come, in the place a problem would be said.
struct ProgressRow: View {
    let text: String
    /// How VoiceOver says it, where the shown words are figures it would read as a fraction.
    var spoken: String?
    /// What stops it, beside it — under it when there is no room.
    var action: (title: String, run: () -> Void)?

    var body: some View {
        Group {
            if let action {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.x12) {
                        label
                        Spacer(minLength: .zero)
                        button(action)
                    }
                    VStack(alignment: .leading, spacing: Space.x12) {
                        label
                        button(action)
                    }
                }
            } else {
                label
            }
        }
        .padding(Space.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Radius.card, style: .continuous))
    }

    private var label: some View {
        Label {
            Text(text).font(.subheadline).monospacedDigit()
        } icon: {
            ProgressView().controlSize(.small)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken ?? text)
    }

    private func button(_ action: (title: String, run: () -> Void)) -> some View {
        Button(action: action.run) {
            Text(action.title).frame(minHeight: Size.borderedLabel)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }
}

struct ProblemRow: View {
    let text: String
    /// What mends it, beside it — under it when there is no room.
    var action: (title: String, run: () -> Void)?

    var body: some View {
        Group {
            if let action {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.x12) {
                        label
                        Spacer(minLength: .zero)
                        button(action)
                    }
                    VStack(alignment: .leading, spacing: Space.x12) {
                        label
                        button(action)
                    }
                }
            } else {
                label
            }
        }
        .padding(Space.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Radius.card, style: .continuous))
    }

    private var label: some View {
        Label {
            Text(text).font(.subheadline)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func button(_ action: (title: String, run: () -> Void)) -> some View {
        Button(action: action.run) {
            Text(action.title).frame(minHeight: Size.borderedLabel)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
    }
}

/// A finished transcript into a language, or again into another: the one it is in now is checked.
struct TranslateToMenu: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    let current: String?
    /// The language the transcript was heard in: not one to translate it into, once it is known.
    let source: String

    var body: some View {
        Menu {
            Picker(L("Translate To"), selection: target) {
                ForEach(model.translationChoices.filter { $0.0 != source }, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(L("Translate To"), systemImage: "translate")
        }
        .disabled(!model.canTranslate(id))
    }

    private var target: Binding<String?> {
        Binding { current } set: { language in
            // The language it is in already: nothing to do.
            guard let language, language != current else { return }
            if model.needsTextKey { model.requestKey(then: .translateInto(id, language)); return }
            model.translate(id, into: language)
        }
    }
}

/// Copy the transcript, or share it as a file in one of the export formats.
struct ShareMenu: View {
    let record: TranscriptRecord

    var body: some View {
        Menu {
            Button(L("Copy Transcript"), systemImage: "doc.on.doc") {
                UIPasteboard.general.string = TranscriptExport.render(record, as: .text)
            }
            Divider()
            ForEach(ExportFormat.allCases) { format in
                ShareLink(item: ExportedTranscript(record: record, format: format), preview: SharePreview(record.shownTitle, icon: Image(systemName: "doc.text"))) {
                    Text(format.title)
                }
            }
        } label: {
            Label(T("Share"), systemImage: "square.and.arrow.up")
        }
    }
}
