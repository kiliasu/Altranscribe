import SwiftUI
import AltranscribeCore

/// A transcript as a row shows it, small enough to compare cheaply while a session writes to its record.
struct RowInfo: Identifiable, Equatable {
    let id: UUID
    let title: String
    let createdAt: Date
    let duration: Double
    let status: RecordStatus
    let hasRecording: Bool
    init(_ record: TranscriptRecord) {
        id = record.id; title = record.shownTitle; createdAt = record.createdAt
        duration = record.duration; status = record.status; hasRecording = record.hasRecording == true
    }
}

/// The library's groups: days, then months, then years, newest first. The running session isn't one of them.
struct LibrarySection: Identifiable {
    let id: String
    let title: String
    var rows: [RowInfo]

    static func make(_ records: [TranscriptRecord], query: String, active: UUID?, now: Date = .now) -> [LibrarySection] {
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
        for record in records where record.id != active
            && (trimmed.isEmpty || record.matches(trimmed) || record.shownTitle.localizedStandardContains(trimmed)) {
            let row = RowInfo(record)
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
    /// Whether the library is a sidebar beside the transcript. The column itself always reports a compact width, so the
    /// window's width class is handed in.
    let regular: Bool
    @Binding var selection: UUID?
    @Binding var sheet: AppSheet?
    let bottomControl: LibraryBottom
    let start: () -> Void
    let vocabulary: () -> Void
    let openSession: () -> Void
    let namespace: Namespace.ID
    @State private var query = ""
    @State private var sections: [LibrarySection] = []
    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var deleting: UUID?
    @State private var barHeight: CGFloat = .zero

    var body: some View {
        list
            .overlay {
                if sections.isEmpty {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView(L("No Transcripts"), systemImage: "waveform")
                    } else {
                        ContentUnavailableView(L("No Results"), systemImage: "magnifyingglass")
                    }
                }
            }
            .navigationTitle(L("Transcripts"))
            .modifier(SidebarTitle(regular: regular))
            .modifier(LibrarySearch(regular: regular, query: $query))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    PairMenu(vocabulary: vocabulary)
                        .disabled(model.phase != .idle)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { sheet = .settings } label: { Label(T("Settings"), systemImage: "gearshape") }
                        .keyboardShortcut(",", modifiers: .command)
                }
            }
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
            .onChange(of: model.activeRecordID) { rebuild() }
            .onChange(of: query) { rebuild() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { rebuild() } }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in rebuild() }
    }

    @ViewBuilder private var bottom: some View {
        switch bottomControl {
        case .dock: CaptureDock(model: model, start: start, namespace: namespace)
        case .sessionBar: SessionBar(model: model, open: openSession, namespace: namespace, inset: false)
        case .none: EmptyView()
        }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.rows) { row in item(row) }
                }
            }
        }
        .modifier(LibraryListStyle(sidebar: regular))
        .fadesUnderBottomBar(barHeight)
        // Where the rows fade, the page shows the colour the grouped list itself stands on.
        .background { if !regular { Color(.systemGroupedBackground).ignoresSafeArea() } }
        // On a narrow screen the dock steps back while a sheet covers it, so its red doesn't show through the glass.
        .safeAreaBar(edge: .bottom) {
            bottom
                .modifier(BarHeightReader(height: $barHeight))
                .opacity(sheet == nil || regular ? 1 : .zero)
                .animation(.smooth(duration: 0.2), value: sheet)
        }
    }

    private func item(_ row: RowInfo) -> some View {
        LibraryRow(row: row, missingStretch: model.gapRecords.contains(row.id))
            .tag(row.id)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = row.id }
            }
            .contextMenu { menu(for: row) }
            .confirmationDialog(L("Delete this transcript?"), isPresented: deletingBinding(row.id), titleVisibility: .visible) {
                Button(L("Delete"), role: .destructive) { delete(row.id) }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(row.hasRecording ? L("This deletes the transcript and its saved audio.") : L("This deletes the transcript."))
            }
    }

    private func rebuild() {
        sections = LibrarySection.make(model.records, query: query, active: model.activeRecordID)
    }

    @ViewBuilder private func menu(for row: RowInfo) -> some View {
        ShareLink(item: export(row), preview: SharePreview(row.title)) {
            Label(T("Share"), systemImage: "square.and.arrow.up")
        }
        Button(L("Rename…")) { renameText = row.title; renaming = row.id }
        Divider()
        Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = row.id }
    }

    /// The transcript as a text file, read from the library only when it is shared.
    private func export(_ row: RowInfo) -> ExportedTranscript {
        let model = model, id = row.id
        return ExportedTranscript(title: row.title, format: .text) { @MainActor in model.records.first { $0.id == id } }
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

    var body: some View {
        VStack(alignment: .leading, spacing: Space.x4) {
            HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                Text(row.title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: .zero)
                if missingStretch {
                    Image(systemName: "wifi.slash").font(.subheadline).foregroundStyle(.secondary)
                } else if row.status == .interrupted || row.status == .failed {
                    Image(systemName: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                    Text(rowDate(row.createdAt))
                    Spacer(minLength: .zero)
                    if row.duration >= 1 { Text(clock(row.duration)).monospacedDigit() }
                }
                VStack(alignment: .leading, spacing: Space.x4) {
                    Text(rowDate(row.createdAt))
                    if row.duration >= 1 { Text(clock(row.duration)).monospacedDigit() }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(statusValue)
    }

    private var statusValue: String {
        if missingStretch { return T("Offline") }
        switch row.status {
        case .interrupted: return L("Interrupted")
        case .failed: return T("Failed")
        default: return ""
        }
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

/// Search under the large title on a narrow screen, where the bottom belongs to Record; in the sidebar on a wide one.
private struct LibrarySearch: ViewModifier {
    let regular: Bool
    @Binding var query: String
    func body(content: Content) -> some View {
        if regular {
            content.searchable(text: $query, placement: .sidebar, prompt: L("Search"))
        } else {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: L("Search"))
        }
    }
}

/// In the sidebar the language pair takes the title's place in the bar: the search field and the list already say what
/// the column is, and the title would be squeezed to a letter.
private struct SidebarTitle: ViewModifier {
    let regular: Bool
    func body(content: Content) -> some View {
        if regular { content.toolbar(removing: .title) } else { content }
    }
}
