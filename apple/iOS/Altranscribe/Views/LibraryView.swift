import SwiftUI
import UniformTypeIdentifiers
import AltranscribeCore

/// A transcript as a row shows it, small enough to compare cheaply while a session writes to its record.
struct RowInfo: Identifiable, Equatable {
    let id: UUID
    let title: String
    let createdAt: Date
    let duration: Double
    let status: RecordStatus
    let hasRecording: Bool
    let isFile: Bool
    /// What went wrong, as the page says it, for VoiceOver to read with the row.
    let problem: String?
    /// While searching, the line that holds the words looked for, when the title doesn't.
    var snippet: AttributedString?
    /// The line the words were found in, for the page to open at.
    var found: UUID?
    /// Something needs looking at, said on the transcript's page under its title: what went wrong, or lines that failed
    /// to translate. A session the system ended is kept as far as it was heard, and is nothing to look at.
    let attention: Bool
    init(_ record: TranscriptRecord, snippet: AttributedString? = nil, found: UUID? = nil) {
        id = record.id; title = record.shownTitle; createdAt = record.createdAt
        duration = record.duration; status = record.status; hasRecording = record.hasRecording == true
        isFile = record.source == .file
        problem = record.error.map { T($0) }
        self.snippet = snippet
        self.found = found
        // A file still on its way isn't missing anything yet: its lines are translated last.
        attention = record.status != .inProgress && (record.error != nil || AppModel.failedTranslation(record))
    }

    /// How a transcript answers a search: not at all (nil), by its title (a row with no line), or by its words or its
    /// summary (a row with the line that has them). One pass over the text.
    static func match(_ record: TranscriptRecord, query: String) -> RowInfo? {
        if query.isEmpty || record.shownTitle.range(of: query, options: Self.searchOptions) != nil
            || record.title.range(of: query, options: Self.searchOptions) != nil {
            return RowInfo(record)
        }
        for segment in record.segments {
            for text in [segment.text, segment.translation].compactMap({ $0 }) where !text.isEmpty {
                if let found = text.range(of: query, options: Self.searchOptions) {
                    return RowInfo(record, snippet: Self.line(text, around: found), found: segment.id)
                }
            }
        }
        let summary = plain(record.summary ?? "")
        if let found = summary.range(of: query, options: Self.searchOptions) {
            return RowInfo(record, snippet: Self.line(summary, around: found))
        }
        return nil
    }

    static let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    /// The line around the words in a text, when they are there.
    static func snippet(_ text: String, query: String) -> AttributedString? {
        text.range(of: query, options: searchOptions).map { line(text, around: $0) }
    }

    /// A summary's words without its Markdown: no heading or list marks, no stars or backticks; lines run on.
    static func plain(_ markdown: String) -> String {
        markdown.split(whereSeparator: \.isNewline).map { line -> String in
            let text = String(line).trimmingCharacters(in: .whitespaces).replacing(/^(#{1,6}|[-*+•]|\d+[.)]|>)\s+/, with: "")
            let inline = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            return inline.map { String($0.characters) } ?? text
        }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    }

    /// The words found, from a word or so before them and about two lines long, the words themselves in the text
    /// colour and bolder.
    private static func line(_ text: String, around found: Range<String.Index>) -> AttributedString {
        var start = text.index(found.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
        if start > text.startIndex, let space = text[start..<found.lowerBound].firstIndex(where: \.isWhitespace) {
            start = text.index(after: space)
        }
        let end = text.index(found.upperBound, offsetBy: 140, limitedBy: text.endIndex) ?? text.endIndex
        let shown = (start > text.startIndex ? "…" : "") + String(text[start..<end]) + (end < text.endIndex ? "…" : "")
        var line = AttributedString(shown)
        if let match = line.range(of: String(text[found])) {
            line[match].foregroundColor = .primary
            line[match].font = .subheadline.weight(.semibold)
        }
        return line
    }
}

/// The library's groups: days, then months, then years, newest first. The running session isn't one of them.
struct LibrarySection: Identifiable {
    let id: String
    let title: String
    var rows: [RowInfo]

    /// `files` are the transcripts of files still being transcribed, in the order they were picked: they make the In
    /// Progress group at the top, and join their day once done.
    static func make(_ records: [TranscriptRecord], query: String, active: UUID?, files: [UUID] = [],
                     now: Date = .now, row: ((TranscriptRecord) -> RowInfo?)? = nil) -> [LibrarySection] {
        let calendar = Calendar.current
        let locale = displayLocale
        let today = calendar.startOfDay(for: now)
        var sections: [LibrarySection] = []
        func add(_ id: String, _ title: @autoclosure () -> String, _ row: RowInfo) {
            if sections.last?.id == id { sections[sections.count - 1].rows.append(row) }
            else if let index = sections.firstIndex(where: { $0.id == id }) { sections[index].rows.append(row) }
            else { sections.append(LibrarySection(id: id, title: title(), rows: [row])) }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // A default title is found under the name it shows, in either language.
        let match = row ?? { RowInfo.match($0, query: trimmed) }
        let running = Set(files)
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inProgress = files.compactMap { byID[$0] }.compactMap(match)
        if !inProgress.isEmpty { sections.append(LibrarySection(id: "inProgress", title: L("In Progress"), rows: inProgress)) }
        // Newest first by when each was added; a file's own recording date is in its Info.
        for record in records.sorted(by: { $0.createdAt > $1.createdAt }) where record.id != active && !running.contains(record.id) {
            guard let row = match(record) else { continue }
            let day = calendar.startOfDay(for: record.createdAt)
            let days = calendar.dateComponents([.day], from: day, to: today).day ?? 0
            switch days {
            case ...0: add("today", L("Today"), row)
            case 1: add("yesterday", L("Yesterday"), row)
            case 2...7: add("week", L("Previous 7 Days"), row)
            case 8...30: add("month", L("Previous 30 Days"), row)
            default:
                if calendar.isDate(record.createdAt, equalTo: now, toGranularity: .year) {
                    let month = calendar.component(.month, from: record.createdAt)
                    add("m\(month)", record.createdAt.formatted(.dateTime.month(.wide).locale(locale)), row)
                } else {
                    let year = calendar.component(.year, from: record.createdAt)
                    add("y\(year)", record.createdAt.formatted(.dateTime.year().locale(locale)), row)
                }
            }
        }
        return sections
    }
}

/// What sits at the bottom of the library.
enum LibraryBottom: Equatable { case dock, sessionBar, none }

/// Every finished transcript, grouped by when it was made; at the bottom the dock, or the running session's bar.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// Whether the library is a sidebar beside the transcript. The column itself always reports a compact width, so the
    /// window's width class is handed in.
    let regular: Bool
    @Binding var selection: UUID?
    /// Where the words searched for are in the transcript opened from the results.
    @Binding var reveal: SearchReveal?
    /// Whether the search field is in use.
    @Binding var searchShown: Bool
    @Binding var query: String
    /// Counts the menu bar's Search: each one puts the keyboard in the field, its words kept.
    let findRequests: Int
    /// Whether a dialog of the library's own is up, so the menu bar waits.
    @Binding var dialogUp: Bool
    @Binding var sheet: AppSheet?
    let bottomControl: LibraryBottom
    let start: () -> Void
    let vocabulary: () -> Void
    let pickFiles: () -> Void
    let pickPhotos: () -> Void
    let openSession: () -> Void
    let namespace: Namespace.ID
    @State private var sections: [LibrarySection] = []
    @State private var index = SearchIndex()
    @State private var searching: Task<Void, Never>?
    /// Counts the rebuilds, so a search that took longer than a newer rebuild doesn't replace it.
    @State private var generation = 0
    /// Whether the rows have been built once. Until then they are made as the list is drawn, so it never opens on an
    /// empty library for a moment.
    @State private var built = false
    @FocusState private var searchFocused: Bool

    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var deleting: UUID?
    @State private var barHeight: CGFloat = .zero
    /// Choosing several transcripts at once, to share or delete them together.
    @State private var selecting = false
    @State private var picked: Set<UUID> = []
    @State private var deletingPicked = false

    var body: some View {
        list
            .overlay {
                if shown.isEmpty {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView(L("No Transcripts"), systemImage: "waveform")
                    } else {
                        ContentUnavailableView(L("No Results"), systemImage: "magnifyingglass")
                    }
                }
            }
            .navigationTitle(L("Transcripts"))
            .navigationBarTitleDisplayMode(.large)
            .modifier(LibrarySearch(regular: regular, query: $query, shown: $searchShown, focused: $searchFocused))
            .onChange(of: findRequests) {
                searchShown = true
                searchFocused = true
            }
            .onChange(of: renaming != nil || deleting != nil || deletingPicked) { _, up in dialogUp = up }
            .onDisappear { dialogUp = false }
            .toolbar { if selecting { selectionBar } else { libraryBar } }
            .onChange(of: model.recordIDs) { _, ids in picked.formIntersection(ids) }
            .alert(T("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(L("Title"), text: $renameText)
                Button(L("Cancel"), role: .cancel) { renaming = nil }
                Button(L("Done")) {
                    if let id = renaming { model.rename(id, title: renameText) }
                    renaming = nil
                }
            }
            // Rebuilt when the library changes, not each time a running transcript grows.
            .onChange(of: model.libraryRevision, initial: true) { rebuild() }
            #if DEBUG
            // Screenshots: a search already typed, or several picked.
            .task {
                let defaults = UserDefaults.standard
                if let search = defaults.string(forKey: "AltranscribeDemoSearch") {
                    query = search
                    // As if typed: the field in view, with its words.
                    try? await Task.sleep(for: .seconds(1))
                    searchShown = true
                }
                let count = defaults.integer(forKey: "AltranscribeDemoSelect")
                if count > 0 {
                    // As if chosen from "⋯", then tapped: the list settles into choosing before rows are picked.
                    try? await Task.sleep(for: .milliseconds(1500))
                    beginSelecting()
                    try? await Task.sleep(for: .milliseconds(600))
                    picked = Set(sections.flatMap(\.rows).dropFirst().prefix(count).map(\.id))
                }
            }
            #endif
            .onChange(of: model.activeRecordID) { rebuild() }
            .onChange(of: model.fileOrder) { withAnimation(.smooth(duration: 0.3)) { rebuild() } }
            // On a narrow screen nothing stands at the foot but the system's own bar once the session's bar is gone.
            .onChange(of: bottomControl) { old, bottom in
                if !regular && bottom != .sessionBar { barHeight = .zero }
                // The session's page went over the library, from its bar or from the Lock Screen: choosing ends, so
                // Escape has one thing to close.
                if old == .sessionBar, bottom != .sessionBar, model.phase != .idle, selecting { endSelecting() }
            }
            .task(id: query) {
                // Typing settles before the library is searched again.
                try? await Task.sleep(for: .milliseconds(150))
                if !Task.isCancelled { rebuild() }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { rebuild() } }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in rebuild() }
    }

    @ViewBuilder private var bottom: some View {
        switch bottomControl {
        case .dock: if regular { CaptureDock(model: model, start: start, vocabulary: vocabulary, namespace: namespace) }
        case .sessionBar:
            // The session's page goes over a library that has stopped choosing: its Done and Collapse both take Escape.
            SessionBar(model: model, open: { if selecting { endSelecting() }; openSession() }, namespace: namespace, inset: false)
        case .none: EmptyView()
        }
    }

    /// One list in both modes, so choosing several keeps the place: its selection is the one transcript shown, or the
    /// ones picked.
    private var list: some View {
        List(selection: listSelection) { rows }
        .environment(\.editMode, .constant(selecting ? .active : .inactive))
        .modifier(LibraryListStyle(sidebar: regular))
        // Sound and video dropped on the library are transcribed like picked ones.
        .dropDestination(for: DroppedMedia.self) { items, _ in
            model.offerFiles(items.map(\.url))
            return !items.isEmpty
        }
        .fadesUnderBottomBar(barHeight)
        // Where the rows fade, the page shows the colour the grouped list itself stands on.
        .background { if !regular { Color(.systemGroupedBackground).ignoresSafeArea() } }
        // The dock steps back while a sheet is up, so its red doesn't show through the sheet's glass.
        .safeAreaBar(edge: .bottom) {
            // While choosing, a running session keeps its bar: its time, and Stop.
            if !selecting || bottomControl == .sessionBar {
                bottom
                    .modifier(BarHeightReader(height: $barHeight))
                    .opacity(sheet == nil ? 1 : .zero)
                    .animation(.smooth(duration: 0.2), value: sheet)
            }
        }
    }

    private var listSelection: Binding<Set<UUID>> {
        Binding {
            selecting ? picked : selection.map { [$0] } ?? []
        } set: { ids in
            // A ⌘- or shift-click hands over several: the one just clicked is the one to show.
            if selecting { picked = ids; return }
            let chosen = ids.subtracting(selection.map { [$0] } ?? []).first ?? ids.first
            // Opened from search results, the page goes to the words.
            let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let row = sections.lazy.flatMap(\.rows).first { $0.id == chosen }
            reveal = words.isEmpty ? nil : row.map { SearchReveal(record: $0.id, segment: $0.found, query: words) }
            selection = chosen
        }
    }

    @ViewBuilder private var rows: some View {
        ForEach(shown) { section in
            Section(section.title) {
                ForEach(section.rows) { row in item(row) }
            }
        }
    }

    // MARK: The top and bottom bars

    @ToolbarContentBuilder private var libraryBar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Button(T("Photos"), systemImage: "photo.on.rectangle", action: pickPhotos)
                Button(T("Files"), systemImage: "folder", action: pickFiles)
            } label: {
                Label(L("Import"), systemImage: "plus")
            }
            Menu {
                Button(T("Select"), systemImage: "checkmark.circle") { beginSelecting() }
                    .disabled(sections.isEmpty)
                Button(T("Settings"), systemImage: "gearshape") { sheet = .settings }
            } label: {
                Label(L("More"), systemImage: "ellipsis")
            }
        }
        if !regular && bottomControl == .dock {
            // One row at the foot, as in Notes: the language, Record in the middle, and search, which opens into a
            // field above the keyboard.
            ToolbarItem(placement: .bottomBar) {
                PairMenu(vocabulary: vocabulary)
                    .disabled(model.phase != .idle)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                // On its side the bar is low: Record takes the size of a page's.
                RecordButton(kind: verticalSizeClass == .compact ? .small : .large, model: model, start: start)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    // Under a sheet the red would show through its glass.
                    .opacity(sheet == nil ? 1 : .zero)
                    .animation(.smooth(duration: 0.2), value: sheet)
                    .matchedTransitionSource(id: SessionTransition.id, in: namespace)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        } else if !regular {
            // While a session's bar stands in for Record, search stays at the foot on its own.
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
    }

    @ToolbarContentBuilder private var selectionBar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(allPicked ? L("Deselect All") : L("Select All")) {
                picked = allPicked ? [] : Set(sections.flatMap(\.rows).map(\.id))
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(L("Done")) { endSelecting() }
                .keyboardShortcut(.cancelAction)
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                ForEach(ExportFormat.allCases) { format in
                    ShareLink(items: pickedRows.map { export($0, as: format) }) { item in
                        SharePreview(item.title, icon: Image(systemName: "doc.text"))
                    } label: {
                        Text(format.title)
                    }
                }
            } label: {
                Label(T("Share"), systemImage: "square.and.arrow.up")
            }
            .disabled(picked.isEmpty)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        // The title stays; the count sits between the two actions, as in Mail.
        ToolbarItem(placement: .bottomBar) {
            Text(pickedTitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        }
        // A count, not a control: no glass behind it.
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button(L("Delete"), systemImage: "trash", role: .destructive) { deletingPicked = true }
                .disabled(picked.isEmpty)
                .confirmationDialog(deletePickedTitle, isPresented: $deletingPicked, titleVisibility: .visible) {
                    Button(L("Delete"), role: .destructive) { deletePicked() }
                    Button(L("Cancel"), role: .cancel) {}
                } message: {
                    let audio = pickedRows.contains(where: \.hasRecording)
                    if picked.count == 1 {
                        Text(audio ? L("This deletes the transcript and its saved audio.") : L("This deletes the transcript."))
                    } else {
                        Text(audio ? T("This deletes the transcripts and their saved audio.") : T("This deletes the transcripts."))
                    }
                }
        }
    }

    private var allPicked: Bool {
        let all = Set(sections.flatMap(\.rows).map(\.id))
        return !all.isEmpty && all.isSubset(of: picked)
    }

    /// The rows picked, in the library's order: read from the rows, so the bars don't follow every word of a running
    /// session.
    private var pickedRows: [RowInfo] { sections.flatMap(\.rows).filter { picked.contains($0.id) } }

    private var pickedTitle: String { picked.isEmpty ? T("Select") : T("%@ Selected", picked.count.formatted()) }

    private var deletePickedTitle: String {
        picked.count == 1 ? L("Delete this transcript?") : T("Delete %@ transcripts?", picked.count.formatted())
    }

    private func beginSelecting() {
        picked = []
        withAnimation(.smooth(duration: 0.25)) { selecting = true }
    }

    private func endSelecting() {
        withAnimation(.smooth(duration: 0.25)) { selecting = false }
        picked = []
    }

    private func deletePicked() {
        for id in picked where id != model.activeRecordID {
            if selection == id { selection = nil }
            model.delete(id)
        }
        endSelecting()
    }

    @ViewBuilder private func item(_ row: RowInfo) -> some View {
        if let job = model.fileJobs[row.id] {
            LibraryRow(row: row, missingStretch: false, progress: job.progress, running: job.running,
                       indeterminate: job.copying || (job.running && job.indeterminate))
                .tag(row.id)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(L("Cancel"), systemImage: "xmark", role: .destructive) { model.cancelFile(row.id) }
                }
                .contextMenu(menuItems: {
                    if !selecting { Button(L("Cancel"), systemImage: "xmark", role: .destructive) { model.cancelFile(row.id) } }
                })
        } else {
            finished(row)
        }
    }

    private func finished(_ row: RowInfo) -> some View {
        LibraryRow(row: row, missingStretch: model.gapRecords.contains(row.id), sending: model.sendsTranslations(row.id))
            .tag(row.id)
            // Dragged out — to Files, Mail, Notes, another app beside it — a transcript goes as a text file.
            .draggable(export(row, as: .text))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // Red without the destructive role: with it the list takes the row away before it is confirmed, and on
                // iPad the confirmation, which points at the row, goes with it.
                Button(L("Delete"), systemImage: "trash") { deleting = row.id }
                    .tint(.red)
            }
            .contextMenu(menuItems: { if !selecting { menu(for: row) } })
            .confirmationDialog(L("Delete this transcript?"), isPresented: deletingBinding(row.id), titleVisibility: .visible) {
                Button(L("Delete"), role: .destructive) { delete(row.id) }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(row.hasRecording ? L("This deletes the transcript and its saved audio.") : L("This deletes the transcript."))
            }
    }

    private func rebuild() {
        generation += 1
        searching?.cancel()
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            show(LibrarySection.make(model.records, query: "", active: model.activeRecordID, files: model.fileOrder))
            return
        }
        // Searching reads every transcript's words: away from the typing, and given up when the words change.
        let records = model.records, active = model.activeRecordID, files = model.fileOrder
        let index = index, mine = generation
        searching = Task {
            guard let found = await index.sections(records, query: words, active: active, files: files),
                  !Task.isCancelled, mine == generation else { return }
            show(found)
        }
    }

    /// The rows as the list draws them.
    private var shown: [LibrarySection] {
        built ? sections : LibrarySection.make(model.records, query: "", active: model.activeRecordID, files: model.fileOrder)
    }

    private func show(_ made: [LibrarySection]) {
        sections = made
        built = true
        // Only what can be seen stays picked: a search that hides a row lets it go.
        if selecting { picked.formIntersection(sections.flatMap(\.rows).map(\.id)) }
    }

    @ViewBuilder private func menu(for row: RowInfo) -> some View {
        Menu {
            ForEach(ExportFormat.allCases) { format in
                ShareLink(item: export(row, as: format), preview: SharePreview(row.title, icon: Image(systemName: "doc.text"))) { Text(format.title) }
            }
        } label: {
            Label(T("Share"), systemImage: "square.and.arrow.up")
        }
        Button(L("Info"), systemImage: "info.circle") { sheet = .info(row.id) }
        Button(L("Rename…"), systemImage: "pencil") { renameText = row.title; renaming = row.id }
        // From the row, not the transcript: a row's menu doesn't follow every word of a running session.
        if model.canTranscribeAgain(row.id, isFile: row.isFile, status: row.status) {
            Button(T("Transcribe Again"), systemImage: "arrow.clockwise") { model.transcribeAgain(row.id) }
        }
        Divider()
        Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = row.id }
    }

    /// The transcript as a file of a format, read from the library only when it is shared.
    private func export(_ row: RowInfo, as format: ExportFormat) -> ExportedTranscript {
        let model = model, id = row.id
        return ExportedTranscript(title: row.title, format: format) { @MainActor in model.records.first { $0.id == id } }
    }

    private func deletingBinding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { deleting == id }, set: { if !$0, deleting == id { deleting = nil } })
    }

    private func delete(_ id: UUID) {
        if selection == id { selection = nil }
        model.delete(id)
        deleting = nil
    }
}

/// One transcript in the list: its title; when it was made and how long it runs; a glyph only when it needs looking at.
struct LibraryRow: View {
    let row: RowInfo
    let missingStretch: Bool
    /// A file still being transcribed: how far it got, whether it is the one running now, and whether how far can't
    /// be told (it is being copied in, or its length is unknown).
    var progress: Double?
    var running = false
    var indeterminate = false
    /// Lines of it are being sent to be translated: a failure among them isn't one yet.
    var sending = false

    @Environment(\.dynamicTypeSize) private var typeSize

    private var attention: Bool { row.attention && !(sending && row.status == .completed) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x4) {
            HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                Text(row.title)
                    .font(.headline)
                    // At the largest sizes a title takes the lines it needs rather than losing its end.
                    .lineLimit(typeSize.isAccessibilitySize ? 6 : 2)
                Spacer(minLength: .zero)
                // The row's value says these in words.
                if missingStretch {
                    Image(systemName: "wifi.slash").font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
                } else if attention {
                    Image(systemName: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
            }
            if let snippet = row.snippet {
                Text(snippet)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                    Text(rowDate(row.createdAt))
                    Spacer(minLength: .zero)
                    length
                }
                VStack(alignment: .leading, spacing: Space.x4) {
                    Text(rowDate(row.createdAt))
                    length
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(statusValue)
    }

    /// How far a file has got, or how long the transcript runs, read out as a length rather than as a time of day.
    @ViewBuilder private var length: some View {
        if let progress {
            ProgressRing(value: progress, active: running, indeterminate: indeterminate)
        } else if row.duration >= 1 {
            Text(clock(row.duration)).monospacedDigit().accessibilityLabel(spokenLength(row.duration))
        }
    }

    private var statusValue: String {
        if let progress { return L("In Progress") + ", " + progress.formatted(.percent.precision(.fractionLength(0))) }
        if missingStretch { return T("Offline") }
        guard attention else { return "" }
        return row.problem ?? T("Not translated")
    }
}

/// A sidebar beside the transcript; on a narrow screen, days as grouped cards, as Notes shows its notes, so a day's name
/// never floats over the rows beneath it.
private struct LibraryListStyle: ViewModifier {
    let sidebar: Bool
    func body(content: Content) -> some View {
        if sidebar { content.listStyle(.sidebar) } else { content.listStyle(.insetGrouped) }
    }
}

/// Search where the system puts it, which keeps the large title — one kept under the title would fold it away: on a
/// narrow screen a button in the foot's one row beside Record, opening into a field above the keyboard, as in Notes;
/// at the top of a wide screen's sidebar.
private struct LibrarySearch: ViewModifier {
    let regular: Bool
    @Binding var query: String
    @Binding var shown: Bool
    var focused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if regular {
            content.searchable(text: $query, isPresented: $shown, placement: .sidebar, prompt: L("Search"))
                .searchFocused(focused)
        } else {
            // A button in the foot's one row, opening into a field above the keyboard.
            content.searchable(text: $query, isPresented: $shown, prompt: L("Search"))
                .searchFocused(focused)
                .searchToolbarBehavior(.minimize)
        }
    }
}

/// How far a file is: a thin grey ring that fills, quieter while the file waits its turn.
struct ProgressRing: View {
    let value: Double
    var active = true
    var indeterminate = false
    @ScaledMetric(relativeTo: .subheadline) private var side = Size.progressRing

    var body: some View {
        if indeterminate {
            ProgressView()
                .controlSize(.mini)
                .frame(width: side, height: side)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - Optical.ringDrop }
                .accessibilityHidden(true)
        } else {
            ring
        }
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: Size.ringLine)
            Circle()
                .trim(from: .zero, to: min(1, max(.zero, value)))
                .stroke(active ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary),
                        style: StrokeStyle(lineWidth: Size.ringLine, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.smooth(duration: 0.3), value: value)
        }
        .frame(width: side, height: side)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - Optical.ringDrop }
        .accessibilityHidden(true)
    }
}

/// A sound or video file dropped on the library, copied while the drop still lends it, into a folder of its own so it
/// keeps its name.
struct DroppedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .audiovisualContent) { received in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("Dropped", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return DroppedMedia(url: copy)
        }
    }
}
