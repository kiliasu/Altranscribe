import SwiftUI
import AltranscribeCore

/// What the export sheet offers. The list is taken once, when the sheet opens: a running session changes
/// its transcript with every word, and none of that matters for choosing what to export.
struct BatchExportRequest: Identifiable {
    struct Item: Identifiable {
        let id: UUID
        let title: String
        let detail: String
        let symbol: String
    }
    let id = UUID()
    let items: [Item]
    let selection: Set<UUID>

    init(records: [TranscriptRecord], selection: Set<UUID>) {
        items = records.map { record in
            let date = Localization.date(record.createdAt)
            return Item(id: record.id, title: record.title,
                        detail: record.duration > 0 ? date + " · " + durationText(record.duration) : date,
                        symbol: record.source.symbol)
        }
        self.selection = selection
    }
}

/// Chooses transcripts and one format, then a folder that receives a file for each of them.
struct BatchExportView: View {
    let model: AppModel
    let request: BatchExportRequest
    @AppStorage("batchExportFormat") private var format = ExportFormat.markdown
    @State private var selection: Set<UUID>
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, request: BatchExportRequest) {
        self.model = model; self.request = request
        _selection = State(initialValue: request.selection)
    }

    private var allSelected: Bool { selection.count == request.items.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Export Transcripts")).font(.headline)
                Spacer()
                Button(allSelected ? L("Deselect All") : L("Select All")) {
                    selection = allSelected ? [] : Set(request.items.map(\.id))
                }
                .disabled(request.items.isEmpty)
            }
            List(request.items) { item in
                Toggle(isOn: Binding(get: { selection.contains(item.id) }, set: { on in
                    if on { selection.insert(item.id) } else { selection.remove(item.id) }
                })) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).lineLimit(1).truncationMode(.middle)
                            Text(item.detail).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: item.symbol).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .toggleStyle(.checkbox)
                .padding(.vertical, 2)
                .listRowSeparator(.hidden)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
            .clipShape(.rect(cornerRadius: Radius.group))
            .overlay {
                if request.items.isEmpty { Text(L("No transcripts yet")).foregroundStyle(.secondary) }
            }
            Picker(L("Format"), selection: $format) {
                ForEach(ExportFormat.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
            HStack {
                Text(L("%@ selected", String(selection.count))).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Export…")) {
                    guard let folder = model.chooseExportFolder() else { return }
                    let ids = request.items.map(\.id).filter(selection.contains)
                    dismiss()
                    Task { await model.export(ids, format: format, into: folder) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480, height: 520)
    }
}
