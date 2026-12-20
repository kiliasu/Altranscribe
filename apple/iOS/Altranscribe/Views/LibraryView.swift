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
        id = record.id; title = record.title; createdAt = record.createdAt
        duration = record.duration; status = record.status; hasRecording = record.hasRecording == true
    }
}

/// The library's groups: the running session, then days and months, newest first.
struct LibrarySection: Identifiable {
    let id: String
    let title: String
    var rows: [RowInfo]

    static func make(_ records: [TranscriptRecord], query: String, active: UUID?, now: Date = .now) -> [LibrarySection] {
        let calendar = Calendar.current
        let locale = InterfaceLanguage.current.locale
        let today = calendar.startOfDay(for: now)
        var sections: [LibrarySection] = []
        func add(_ id: String, _ title: @autoclosure () -> String, _ row: RowInfo) {
            if sections.last?.id == id { sections[sections.count - 1].rows.append(row) }
            else if let index = sections.firstIndex(where: { $0.id == id }) { sections[index].rows.append(row) }
            else { sections.append(LibrarySection(id: id, title: title(), rows: [row])) }
        }
        if let active, let record = records.first(where: { $0.id == active }) {
            add("progress", L("In Progress"), RowInfo(record))
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        for record in records where record.id != active && (trimmed.isEmpty || record.matches(trimmed)) {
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

/// Every transcript, grouped by when it was made, with the capture controls at the bottom.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    /// Whether the library is a sidebar beside the transcript. The column itself always reports a compact width, so the
    /// window's width class is handed in.
    let regular: Bool
    @Binding var selection: UUID?
    @Binding var sheet: AppSheet?
    let start: () -> Void
    let openActive: () -> Void
    @State private var query = ""
    @State private var sections: [LibrarySection] = []
    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var deleting: UUID?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        list(sections)
        .modifier(LibraryListStyle(sidebar: regular))
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .overlay {
            if model.recordIDs.isEmpty {
                ContentUnavailableView(L("No Transcripts"), systemImage: "waveform")
            } else if sections.isEmpty {
                ContentUnavailableView(L("No Results"), systemImage: "magnifyingglass")
            }
        }
        .navigationTitle(L("Transcripts"))
        .navigationBarTitleDisplayMode(regular ? .inline : .large)
        .searchable(text: $query, placement: regular ? .sidebar : .automatic, prompt: L("Search"))
        .searchToolbarBehavior(.minimize)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { sheet = .settings } label: { Label(T("Settings"), systemImage: "gearshape") }
            }
            CaptureToolbar(model: model, showsSearch: !regular, start: start, open: openActive, options: { sheet = .options })
        }
        // Rebuilt when the library changes, not each time a running transcript grows.
        .onChange(of: model.libraryRevision, initial: true) { rebuild() }
        .onChange(of: query) { rebuild() }
        // Today and Yesterday move on at midnight, and while the app was away.
        .onChange(of: scenePhase) { _, phase in if phase == .active { rebuild() } }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in rebuild() }
        .alert(T("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("Title"), text: $renameText)
            Button(L("Cancel"), role: .cancel) { renaming = nil }
            Button(L("Done")) {
                if let id = renaming { model.rename(id, title: renameText) }
                renaming = nil
            }
        }
    }

    private func list(_ sections: [LibrarySection]) -> some View {
        List(selection: $selection) {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.rows) { row in item(row) }
                }
            }
        }
    }

    private func item(_ row: RowInfo) -> some View {
        LibraryRow(row: row, running: row.id == model.activeRecordID, model: model)
            .tag(row.id)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if row.id != model.activeRecordID {
                    Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = row.id }
                }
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
        if row.id != model.activeRecordID {
            ShareLink(item: export(row), preview: SharePreview(row.title)) {
                Label(T("Share"), systemImage: "square.and.arrow.up")
            }
            Button(L("Rename…")) { renameText = row.title; renaming = row.id }
            Divider()
            Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = row.id }
        }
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

/// One transcript in the list: its title, when it was made and how long it runs; a running session shows its clock.
struct LibraryRow: View {
    let row: RowInfo
    let running: Bool
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if !running, row.status == .interrupted || row.status == .failed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(row.status == .failed ? Color.red : Color.orange)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(rowDate(row.createdAt))
                Spacer(minLength: 0)
                if running {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        // A still dot here: the one in the bar already pulses.
                        Text(Image(systemName: model.phase == .paused ? "pause.fill" : "circle.fill"))
                            .font(.system(size: model.phase == .paused ? 11 : 8))
                            .foregroundStyle(model.phase == .paused ? Color.secondary : Color.red)
                            .baselineOffset(model.phase == .paused ? 0 : 1.5)
                        SessionClock(model: model)
                    }
                } else if row.duration >= 1 {
                    Text(clock(row.duration)).monospacedDigit()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(statusValue)
    }

    private var statusValue: String {
        if running { return L("In Progress") }
        switch row.status {
        case .interrupted: return L("Interrupted")
        case .failed: return T("Failed")
        default: return ""
        }
    }
}

/// A sidebar beside the transcript; on a narrow screen, rows from edge to edge.
private struct LibraryListStyle: ViewModifier {
    let sidebar: Bool
    func body(content: Content) -> some View {
        if sidebar { content.listStyle(.sidebar) } else { content.listStyle(.plain) }
    }
}
