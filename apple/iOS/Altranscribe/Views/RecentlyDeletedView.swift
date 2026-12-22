import SwiftUI
import AltranscribeCore

/// Transcripts deleted in the last 30 days, with their recordings: each can come back, or go for good.
struct RecentlyDeletedView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var items: [AppModel.DeletedTranscript]?
    @State private var deleting: UUID?
    @State private var deletingAll = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(items ?? []) { item in
                    row(item)
                        .swipeActions(edge: .leading) {
                            Button(T("Recover"), systemImage: "arrow.uturn.backward") { recover([item.id]) }
                                .tint(Color(.systemGray))
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            // Red without the destructive role, which takes the row away before it is confirmed.
                            Button(L("Delete"), systemImage: "trash") { deleting = item.id }
                                .tint(.red)
                        }
                        .contextMenu {
                            Button(T("Recover"), systemImage: "arrow.uturn.backward") { recover([item.id]) }
                            Button(L("Delete"), systemImage: "trash", role: .destructive) { deleting = item.id }
                        }
                        .confirmationDialog(L("Delete this transcript?"), isPresented: deletingBinding(item.id),
                                            titleVisibility: .visible) {
                            Button(L("Delete"), role: .destructive) { deleteForever([item.id]) }
                            Button(L("Cancel"), role: .cancel) {}
                        } message: {
                            Text(T("This can't be undone."))
                        }
                }
            }
            // The page's grey is drawn here, not by the list, which is white while it has no rows: before they are read,
            // and once the last one goes.
            .scrollContentBackground(.hidden)
            .background { Color(.systemGroupedBackground).ignoresSafeArea() }
            .overlay {
                if items?.isEmpty == true {
                    ContentUnavailableView(L("No Transcripts"), systemImage: "trash")
                }
            }
            .navigationTitle(T("Recently Deleted"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() }.keyboardShortcut(.cancelAction) }
                if let items, !items.isEmpty {
                    ToolbarItem(placement: .bottomBar) {
                        Button(T("Recover All")) { recover(items.map(\.id)) }
                    }
                    ToolbarSpacer(.flexible, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) {
                        Button(T("Delete All"), role: .destructive) { deletingAll = true }
                            // The bottom bar draws its words in one colour; this one says it deletes.
                            .tint(.red)
                            .confirmationDialog(deleteAllTitle(items.count), isPresented: $deletingAll, titleVisibility: .visible) {
                                Button(T("Delete All"), role: .destructive) { deleteForever(items.map(\.id)) }
                                Button(L("Cancel"), role: .cancel) {}
                            } message: {
                                Text(T("This can't be undone."))
                            }
                    }
                }
            }
        }
        .task { items = await model.recentlyDeleted() }
    }

    private func row(_ item: AppModel.DeletedTranscript) -> some View {
        VStack(alignment: .leading, spacing: Space.x4) {
            Text(item.title)
                .font(.headline)
                .lineLimit(2)
            HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
                // One list without days over it: each row has its own, its year when it isn't this one's.
                Text(deletedDate(item.createdAt))
                Spacer(minLength: .zero)
                if item.duration >= 1 {
                    Text(clock(item.duration)).monospacedDigit().accessibilityLabel(spokenLength(item.duration))
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: T("Recover")) { recover([item.id]) }
    }

    private func deletedDate(_ date: Date) -> String {
        let format = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            ? Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
            : Date.FormatStyle.dateTime.year().month(.abbreviated).day().hour().minute()
        return date.formatted(format.locale(displayLocale))
    }

    private func deleteAllTitle(_ count: Int) -> String {
        count == 1 ? L("Delete this transcript?") : T("Delete %@ transcripts?", count.formatted())
    }

    private func deletingBinding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { deleting == id }, set: { if !$0, deleting == id { deleting = nil } })
    }

    private func recover(_ ids: [UUID]) {
        withAnimation { items?.removeAll { ids.contains($0.id) } }
        Task {
            for id in ids { await model.recover(id) }
            if items?.isEmpty == true { dismiss() }
        }
    }

    private func deleteForever(_ ids: [UUID]) {
        withAnimation { items?.removeAll { ids.contains($0.id) } }
        Task {
            for id in ids { await model.deleteForever(id) }
            if items?.isEmpty == true { dismiss() }
        }
    }
}
