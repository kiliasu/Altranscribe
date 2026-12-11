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

/// Chooses transcripts and one format, then a folder that receives a file for each of them. The sheet stays
/// open while the files are written and says how it went.
struct BatchExportView: View {
    let model: AppModel
    let request: BatchExportRequest
    @AppStorage("batchExportFormat") private var format = ExportFormat.markdown
    @State private var selection: Set<UUID>
    @State private var stage = Stage.choosing
    @State private var work: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private enum Stage: Equatable {
        case choosing
        case exporting(done: Int, total: Int)
        case finished(TranscriptExport.BatchResult, total: Int, folder: URL)
    }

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
                if stage == .choosing {
                    Button(allSelected ? L("Deselect All") : L("Select All")) {
                        selection = allSelected ? [] : Set(request.items.map(\.id))
                    }
                    .disabled(request.items.isEmpty)
                }
            }
            switch stage {
            case .choosing: choosing.transition(.opacity)
            case .exporting(let done, let total): exporting(done: done, total: total).transition(.opacity)
            case .finished(let result, let total, let folder): finished(result, total: total, folder: folder).transition(.opacity)
            }
        }
        .padding(20)
        .frame(width: 480, height: 520)
        .animation(Motion.quick, value: stage)
        .interactiveDismissDisabled(work != nil)
    }

    @ViewBuilder private var choosing: some View {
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
            .accessibilityLabel(item.title)
            .accessibilityHint(item.detail)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
        .clipShape(.rect(cornerRadius: Radius.group))
        .overlay {
            if request.items.isEmpty { Text(L("No transcripts yet")).foregroundStyle(.secondary) }
        }
        .accessibilityLabel(L("Transcripts"))
        Picker(L("Format"), selection: $format) {
            ForEach(ExportFormat.allCases) { Text($0.title).tag($0) }
        }
        .fixedSize()
        HStack {
            Text(L("%@ selected", String(selection.count))).foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Button(L("Cancel"), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L("Export…"), action: export)
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty)
        }
    }

    private func exporting(done: Int, total: Int) -> some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView(value: Double(done), total: Double(max(1, total))) {
                Text(L("Exporting %@ of %@", String(min(total, done + 1)), String(total))).monospacedDigit()
            }
            .accessibilityValue(L("%@ of %@", String(done), String(total)))
            Spacer()
            HStack {
                Spacer()
                Button(L("Stop")) { work?.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func finished(_ result: TranscriptExport.BatchResult, total: Int, folder: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Label {
                Text(L("%@ of %@ transcripts were exported to “%@”.", String(result.files.count), String(total), folder.lastPathComponent))
            } icon: {
                Image(systemName: result.failed.isEmpty && !result.stopped ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.failed.isEmpty && !result.stopped ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
            }
            .font(.title3)
            if result.stopped {
                Text(L("Export was stopped. The files already written are kept.")).foregroundStyle(.secondary)
            }
            if !result.failed.isEmpty {
                Text(L("Not exported: %@. %@", result.failed.prefix(5).formatted(.list(type: .and).locale(InterfaceLanguage.current.locale)) + (result.failed.count > 5 ? "…" : ""),
                       result.reason?.text ?? ""))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            HStack {
                Spacer()
                if !result.files.isEmpty {
                    Button(L("Show in Finder")) { model.showInFinder(result.files) }
                }
                Button(L("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: false)
    }

    private func export() {
        guard let folder = model.chooseExportFolder() else { return }
        let ids = request.items.map(\.id).filter(selection.contains)
        stage = .exporting(done: 0, total: ids.count)
        work = Task {
            let result = await model.export(ids, format: format, into: folder) { done in
                if case .exporting(let shown, let total) = stage, done > shown { stage = .exporting(done: done, total: total) }
            }
            stage = .finished(result, total: ids.count, folder: folder)
            work = nil
        }
    }
}
