import SwiftUI
import NaturalLanguage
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
    /// The language its lines are translated into, if any, and the one they were heard in.
    let targetLanguage: String?
    let language: String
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
        targetLanguage = record.targetLanguage
        language = record.language
        problem = record.error.map { T($0) }
        self.snippet = snippet
        self.found = found
        // A file still on its way isn't missing anything yet: its lines are translated last.
        attention = record.status != .inProgress && (record.error != nil || AppModel.failedTranslation(record))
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
        if start > text.startIndex {
            let before = text[start..<found.lowerBound]
            if let space = before.firstIndex(where: \.isWhitespace) {
                start = text.index(after: space)
            } else if let mark = before.lastIndex(where: \.isPunctuation) {
                // Without spaces, as Chinese and Japanese are written: the clause the words are in.
                start = text.index(after: mark)
            } else {
                // Or the start of a word, as the language's own words go.
                let words = NLTokenizer(unit: .word)
                words.string = text
                let word = words.tokenRange(at: start)
                if word.lowerBound < start { start = min(word.upperBound, found.lowerBound) }
            }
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
    /// `row` is a transcript's row while searching — nil for one that doesn't hold the words — and its plain row otherwise.
    static func make(_ records: [TranscriptRecord], active: UUID?, files: [UUID] = [],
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
        let match = row ?? { RowInfo($0) }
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
    @Environment(\.layoutMetrics) private var metrics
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
    /// The window's width, whose sidebar this may be: a narrower one's bar has less room.
    let windowWidth: CGFloat
    /// While the system's file or photo picker is up over the page.
    let picking: Bool
    let start: () -> Void
    let vocabulary: () -> Void
    let pickFiles: () -> Void
    let pickPhotos: () -> Void
    let openSession: () -> Void
    let namespace: Namespace.ID
    @State private var sections: [LibrarySection] = []
    /// The widest date and length the rows show, for every row to measure itself by.
    @State private var widestLine: DateLine?
    @State private var index = SearchIndex()
    @State private var searching: Task<Void, Never>?
    /// Counts the rebuilds, so a search that took longer than a newer rebuild doesn't replace it.
    @State private var generation = 0
    /// Whether the rows have been built once. Until then they are made as the list is drawn, so it never opens on an
    /// empty library for a moment.
    @State private var built = false
    @FocusState private var searchFocused: Bool
    /// Search asked for from the keyboard in a wide window: the field shown whole rather than as a button.
    @State private var searchOpened = false

    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var deleting: UUID?
    @State private var barHeight: CGFloat = .zero
    /// How tall Recently Deleted's words are.
    @State private var deletedRow: CGFloat = .zero
    /// Where a phone's bottom row put the language and Record, once measured, for each width the window has had: Record
    /// goes on the middle line from it, and a running session's bar starts there.
    @State private var dockPlaced: [CGFloat: CGFloat] = [:]
    /// Choosing several transcripts at once, to share or delete them together.
    @State private var selecting = false
    @State private var picked: Set<UUID> = []
    @State private var deletingPicked = false

    var body: some View {
        list
            // Over the list, which keeps its large title and Recently Deleted, and can still be touched.
            .overlay { if shown.isEmpty { emptyState.allowsHitTesting(false) } }
            // The app's name rather than what the rows plainly are: the first page says which app this is.
            .navigationTitle(AppIdentity.name)
            // A sidebar's bar holds its buttons, and its title is the first row of the list, large, under the window's
            // own controls as in Notes: never cut short beside them, and the same in every window size. Its bar has no
            // large title of its own, also once a narrow window that had one widens.
            .navigationBarTitleDisplayMode(regular ? .inline : .large)
            .toolbar(removing: regular ? .title : nil)
            .modifier(LibrarySearch(regular: regular, query: $query, shown: $searchShown, focused: $searchFocused,
                                    opened: searchOpened, away: searchAway))
            .onChange(of: findRequests) {
                // Shown while it is away, it would take the top bar with it, and Done.
                guard !searchAway else { return }
                // A wide iPad window's field is a button until tapped, and only a tap opens it: from the keyboard it
                // becomes a field first, then takes the keyboard — one that has the keyboard already stays as it is.
                // (Shown can outlast the field: a narrow window's search, widened, is a button again.) A narrow
                // one's, in the foot, opens as a phone's does.
                if regular && !(searchShown && searchFocused) { searchOpened = true }
                searchShown = true
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    // Not behind a sheet that came up meanwhile.
                    if sheet == nil { searchFocused = true }
                }
            }
            // Put away again, it goes back to being a button — once it has finished going, or the bar is left with half
            // of each.
            .task(id: searchShown) {
                guard !searchShown, searchOpened else { return }
                try? await Task.sleep(for: .milliseconds(600))
                if !searchShown { searchOpened = false }
            }
            // A sheet in front takes the keyboard from the field behind it, which would otherwise keep what is typed
            // and Esc.
            .onChange(of: sheet != nil) { _, up in if up { searchFocused = false } }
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
                    // As if typed: the field in view, with its words. An iPad's field stays a button: its pictures
                    // are taken by tapping it.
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
                if !ownsDock && bottom != .sessionBar { barHeight = .zero }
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

    /// Whether the library draws its own foot — Record and the language, or the session's bar — rather than putting
    /// them in the system's bottom bar: on an iPad at any width, where search sits at the top and a window's bar would
    /// put them against its corners; on a phone the bar's one row holds them with search.
    private var ownsDock: Bool { regular || UIDevice.current.userInterfaceIdiom == .pad }

    @ViewBuilder private var bottom: some View {
        switch bottomControl {
        case .dock: if ownsDock { CaptureDock(model: model, start: start, vocabulary: vocabulary, namespace: namespace, trailing: regular) }
        case .sessionBar:
            // On a phone the bar sits in the bottom bar's row beside search; while choosing, that row is the choice's,
            // and the bar stands above it.
            if ownsDock || selecting {
                // The session's page goes over a library that has stopped choosing: its Done and Collapse both take Escape.
                SessionBar(model: model, open: { if selecting { endSelecting() }; openSession() }, namespace: namespace, inset: false)
            }
        case .none: EmptyView()
        }
    }

    /// The app's icon over the words. A sidebar has the words alone, the icon being in the page beside it, and so does a
    /// page too low for both.
    @ViewBuilder private var emptyState: some View {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView(L("No Results"), systemImage: "magnifyingglass")
        } else {
            ViewThatFits(in: .vertical) {
                if !regular {
                    ContentUnavailableView {
                        Label { Text(L("No Transcripts")) } icon: { AppMark(size: Size.emptyMark) }
                    }
                }
                ContentUnavailableView { Label { Text(L("No Transcripts")) } icon: { EmptyView() } }
            }
            .padding(.top, deletedRoom)
        }
    }

    /// What Recently Deleted, the one row an empty library can have, takes at the top, with the room a list keeps
    /// around a row.
    private var deletedRoom: CGFloat { model.deletedCount > 0 ? deletedRow + Space.x44 + Space.x32 : .zero }

    /// A phone's foot holds the choice's actions while choosing, and search nowhere.
    private var searchAway: Bool { selecting && !ownsDock }

    /// One list in both modes, so choosing several keeps the place: its selection is the one transcript shown, or the
    /// ones picked.
    private var list: some View {
        List(selection: listSelection) {
            // While choosing, how many are picked, as Mail's title says it: the foot has no room for it beside its actions.
            if regular { SidebarTitle(text: selecting && !picked.isEmpty ? pickedTitle : AppIdentity.name) }
            rows
            // At the foot, as in Voice Memos, while it holds something: not while searching or choosing.
            if model.deletedCount > 0 && !selecting && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    Button { sheet = .recentlyDeleted } label: {
                        HStack(spacing: Space.x8) {
                            Label(T("Recently Deleted"), systemImage: "trash")
                            Spacer(minLength: .zero)
                            Text(model.deletedCount.formatted()).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { deletedRow = $0 }
                    }
                    .foregroundStyle(.primary)
                    .selectionDisabled()
                }
            }
        }
        .environment(\.editMode, .constant(selecting ? .active : .inactive))
        .environment(\.widestDateLine, widestLine)
        // Neutral grey for what the system tints here — picked rows' checks, and the selected row while the keyboard
        // moves through the list — dark enough for their white marks and words, light or dark.
        .tint(Color("SelectionTint"))
        .modifier(LibraryListStyle(sidebar: regular))
        // Sound and video dropped on the library are transcribed like picked ones.
        .dropDestination(for: DroppedMedia.self) { items, _ in
            model.offerFiles(items.map(\.url))
            return !items.isEmpty
        }
        .fadesUnderBottomBar(ownsFoot ? barHeight : .zero)
        // The rows fade under the bars rather than meeting a line.
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        // The page's grey is drawn here, not by the list, which turns white when it has no rows: it is there where the
        // rows fade, and it stays as the first row comes and the last one goes.
        .scrollContentBackground(regular ? .automatic : .hidden)
        .background { if !regular { Color(.systemGroupedBackground).ignoresSafeArea() } }
        // The dock steps back while a sheet is up, so its red doesn't show through the sheet's glass.
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: .zero) {
                // While choosing, a running session keeps its bar: its time, and Stop.
                if !selecting || bottomControl == .sessionBar { bottom }
                if selecting && ownsDock { selectionFoot }
            }
            .modifier(BarHeightReader(height: $barHeight))
            .opacity(sheet == nil ? 1 : .zero)
            .animation(.smooth(duration: 0.2), value: sheet)
        }
    }

    /// Whether something of the library's own stands at its foot, over the rows, rather than only the system's bar.
    private var ownsFoot: Bool { ownsDock || (selecting && bottomControl == .sessionBar) }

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
            if regular && windowWidth > .zero && windowWidth < Size.roomyWindow {
                // Beside a window's own controls a narrower window's sidebar bar holds little: one menu, never put
                // away in another, importing first.
                Menu {
                    Section(L("Import")) { importButtons }
                    Section { moreButtons }
                } label: {
                    Label(L("More"), systemImage: "ellipsis")
                }
            } else {
                Menu { importButtons } label: { Label(L("Import"), systemImage: "plus") }
                Menu { moreButtons } label: { Label(L("More"), systemImage: "ellipsis") }
            }
        }
        if !ownsDock && bottomControl == .dock {
            // One row at the foot, as in Notes: the language, Record on the middle line — where the transcript's page
            // has it, whatever the language says — and search, which opens into a field above the keyboard. The
            // language and Record are one item, as wide as from the row's start to Record: the row puts the rest by
            // search.
            ToolbarItem(placement: .bottomBar) {
                BarDock(model: model, start: start, vocabulary: vocabulary, namespace: namespace,
                        low: verticalSizeClass == .compact, covered: sheet != nil,
                        unsettled: sheet != nil || picking || searchShown, placed: $dockPlaced)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        } else if !ownsDock && bottomControl == .sessionBar {
            // The session's bar stands in for the language and Record, in the same row as search: from where the
            // language starts, search where it is without a session.
            ToolbarItem(placement: .bottomBar) {
                SessionBar(model: model, open: { if selecting { endSelecting() }; openSession() }, namespace: namespace,
                           inset: false, inBar: true)
                    .frame(width: sessionBarWidth)
                    // Its glass starts where the language's does, over the row's own inset.
                    .padding(.leading, -Size.barItemInset)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        } else if !ownsDock {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
        }
    }

    /// A running session's bar in a phone's bottom row: from where the row's glass starts to a gap before search, as
    /// wide as the row is on either side. A bar gives an item the room it asks for and puts away what no longer fits,
    /// so the bar asks for no more.
    private var sessionBarWidth: CGFloat {
        let window = BarDock.windowWidth
        return max(Size.target * 4, window - BarDock.safeEdge(window: window, placed: dockPlaced) * 2 - Size.barItem - Space.x24)
    }

    /// Sound and video from Files first; from Photos, its videos — the only thing there with sound.
    @ViewBuilder private var importButtons: some View {
        Button(T("Files"), systemImage: "folder", action: pickFiles)
        Button(T("Videos from Photos"), systemImage: "video", action: pickPhotos)
    }

    @ViewBuilder private var moreButtons: some View {
        Button(T("Select"), systemImage: "checkmark.circle") { beginSelecting() }
            .disabled(sections.isEmpty)
        Button(T("Settings"), systemImage: "gearshape") { sheet = .settings }
    }

    @ToolbarContentBuilder private var selectionBar: some ToolbarContent {
        if !ownsDock {
            ToolbarItem(placement: .topBarLeading) { selectAllButton }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(L("Done")) { endSelecting() }
                .keyboardShortcut(.cancelAction)
        }
        // Beside a window's own controls there is room for little: Done is the one that never goes into a menu.
        .visibilityPriority(.high)
        if ownsDock {
            // Done on its own, apart from search, which the system would otherwise put in Done's glass.
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
        }
        if !ownsDock {
            ToolbarItem(placement: .bottomBar) { shareMenu(target: false) }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            // The title stays; the count sits between the two actions, as in Mail.
            ToolbarItem(placement: .bottomBar) {
                Text(pickedTitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            // A count, not a control: no glass behind it.
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) { deleteButton(target: false) }
        }
    }

    /// On an iPad the foot stays the library's own while choosing, at the dock's margins and off a window's corners:
    /// choosing all at the leading edge, what is done with the choice together at the trailing one, and — without a
    /// sidebar title to say it — how many are picked between them.
    private var selectionFoot: some View {
        HStack(spacing: Space.x12) {
            selectAllButton
                .lineLimit(1)
                .fixedSize()
                .buttonStyle(.glass)
            Spacer(minLength: .zero)
            if !regular {
                // Whole or not at all, where a narrow window leaves no room for it.
                ViewThatFits(in: .horizontal) {
                    Text(pickedTitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    Color.clear.frame(width: .zero, height: .zero)
                }
                Spacer(minLength: .zero)
            }
            HStack(spacing: .zero) {
                shareMenu(target: true)
                deleteButton(target: true)
            }
            .labelStyle(.iconOnly)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .padding(.horizontal, metrics.margin)
        .padding(.top, Space.x12)
        .padding(.bottom, Space.x8)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// A label as the library's own foot draws it, a whole target to tap; a bar's is left as the bar sizes it.
    @ViewBuilder private func footLabel(_ label: Label<Text, Image>, target: Bool) -> some View {
        if target { label.frame(minWidth: Size.target, minHeight: Size.target) } else { label }
    }

    /// `target`: drawn in the library's own foot rather than in a bar.
    private func shareMenu(target: Bool) -> some View {
        Menu {
            ForEach(ExportFormat.allCases) { format in
                ShareLink(items: pickedRows.map { export($0, as: format) }) { item in
                    SharePreview(item.title, icon: Image(systemName: "doc.text"))
                } label: {
                    Text(format.title)
                }
            }
        } label: {
            footLabel(Label(T("Share"), systemImage: "square.and.arrow.up"), target: target)
        }
        .disabled(picked.isEmpty)
    }

    private func deleteButton(target: Bool) -> some View {
        Button(role: .destructive) { deletingPicked = true } label: {
            footLabel(Label(L("Delete"), systemImage: "trash"), target: target)
        }
        .disabled(picked.isEmpty)
        .confirmationDialog(deletePickedTitle, isPresented: $deletingPicked, titleVisibility: .visible) {
            Button(L("Delete"), role: .destructive) { deletePicked() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(deletedNote(count: picked.count, recording: pickedRows.contains(where: \.hasRecording)))
        }
    }

    private var selectAllButton: some View {
        Button(allPicked ? L("Deselect All") : L("Select All")) {
            picked = allPicked ? [] : Set(sections.flatMap(\.rows).map(\.id))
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
                Text(deletedNote(count: 1, recording: row.hasRecording))
            }
    }

    private func rebuild() {
        generation += 1
        searching?.cancel()
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            show(LibrarySection.make(model.records, active: model.activeRecordID, files: model.fileOrder))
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
        built ? sections : LibrarySection.make(model.records, active: model.activeRecordID, files: model.fileOrder)
    }

    private func show(_ made: [LibrarySection]) {
        sections = made
        built = true
        widestLine = DateLine.widest(of: made.flatMap(\.rows))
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
        if row.status != .inProgress {
            TranslateToMenu(id: row.id, current: row.targetLanguage, source: row.language)
        }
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
    @Environment(\.widestDateLine) private var widest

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
            // Short of room — a narrow sidebar choosing rows — the weekday shortens before the length takes a line of
            // its own, which keeps the side the other rows show it on; the whole list together, by its widest line.
            ViewThatFits(in: .horizontal) {
                measured(short: false)
                measured(short: true)
                VStack(alignment: .leading, spacing: Space.x4) {
                    Text(rowDate(row.createdAt))
                    length.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(statusValue)
    }

    /// A form of the date and length, as wide as the list's widest in that form, unseen behind it: every row of the
    /// list makes the same choice.
    private func measured(short: Bool) -> some View {
        ZStack(alignment: .leading) {
            if let widest {
                HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                    Text(short ? widest.short : widest.full)
                    Spacer(minLength: .zero)
                    Text(widest.length).monospacedDigit()
                }
                .hidden()
                .accessibilityHidden(true)
            }
            dateAndLength(short: short)
        }
    }

    private func dateAndLength(short: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
            Text(rowDate(row.createdAt, short: short))
            Spacer(minLength: .zero)
            length
        }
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

/// The widest date and length a list's rows show, in each form of the date.
struct DateLine: Equatable {
    var full: String
    var short: String
    var length: String

    /// Found by measuring at one size: which is widest stays so at any other.
    static func widest(of rows: [RowInfo], now: Date = .now) -> DateLine? {
        guard !rows.isEmpty else { return nil }
        let words = UIFont.systemFont(ofSize: 15), digits = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        func widest(_ strings: [String], in font: UIFont) -> String {
            strings.map { ($0, ($0 as NSString).size(withAttributes: [.font: font]).width) }.max { $0.1 < $1.1 }?.0 ?? ""
        }
        return DateLine(full: widest(rows.map { rowDate($0.createdAt, now: now) }, in: words),
                        short: widest(rows.map { rowDate($0.createdAt, now: now, short: true) }, in: words),
                        length: widest(rows.filter { $0.duration >= 1 }.map { clock($0.duration) }, in: digits))
    }
}

extension EnvironmentValues {
    /// The list's widest date line, which each of its rows measures itself by.
    @Entry var widestDateLine: DateLine? = nil
}

/// The app's name as the first row of a sidebar, large, where the window's own controls leave the bar no room for it.
private struct SidebarTitle: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.largeTitle.bold())
            // At the largest sizes a narrow sidebar takes the word smaller rather than cut in two.
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityAddTraits(.isHeader)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            // Its first letter over the rows' words, and as near the first day as a large title stands to a list.
            .listRowInsets(EdgeInsets(top: .zero, leading: Space.x16, bottom: .zero, trailing: Space.x16))
            .selectionDisabled()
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
    /// Asked for from the keyboard in a wide window: the field shown whole, which the keyboard can go into.
    let opened: Bool
    /// While a phone's foot holds the choice's actions, and search nowhere. One that is a button goes to the top bar
    /// then, unseen, and stays there beside the foot's own once choosing ends.
    let away: Bool

    func body(content: Content) -> some View {
        if regular {
            content.searchable(text: $query, isPresented: $shown, prompt: L("Search"))
                .searchFocused(focused)
                .searchToolbarBehavior(opened ? .automatic : .minimize)
        } else {
            // A button in the foot's one row, opening into a field above the keyboard.
            content.searchable(text: $query, isPresented: $shown, prompt: L("Search"))
                .searchFocused(focused)
                .searchToolbarBehavior(away ? .automatic : .minimize)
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
