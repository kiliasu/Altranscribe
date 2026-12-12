import SwiftUI
import AltranscribeCore

/// What the export sheet offers. The list is taken once, when the sheet opens: a running session changes
/// its transcript with every word, and none of that matters for choosing what to export.
struct BatchExportRequest: Identifiable {
    struct Item: Identifiable {
        let id: UUID
        let title: String
        let date: String
        let duration: String?
        let notes: ExportNotes
    }
    let id = UUID()
    let items: [Item]
    let selection: Set<UUID>

    init(records: [TranscriptRecord], selection: Set<UUID>) {
        // Keep a stable order as boxes are toggled, putting the initial search hits in view first.
        let first = records.filter { selection.contains($0.id) }
        let rest = records.filter { !selection.contains($0.id) }
        items = (first + rest).map { record in
            Item(id: record.id, title: record.title, date: Localization.date(record.createdAt),
                 duration: record.duration > 0 ? durationText(record.duration) : nil,
                 notes: ExportNotes(record))
        }
        self.selection = selection.intersection(items.map(\.id))
    }

    func notes(for ids: Set<UUID>, format: ExportFormat) -> String? {
        items.reduce(into: ExportNotes()) { warnings, item in
            if ids.contains(item.id) { warnings.formUnion(item.notes) }
        }.message(for: format)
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
    @State private var exportedNotes: String?
    @State private var work: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private enum Stage: Equatable {
        case choosing
        case exporting(done: Int, total: Int)
        case finished(TranscriptExport.BatchResult, total: Int)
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
                    Text(L("%@ of %@ selected", String(selection.count), String(request.items.count)))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Button(allSelected ? L("Deselect All") : L("Select Entire Library")) {
                        selection = allSelected ? [] : Set(request.items.map(\.id))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(request.items.isEmpty)
                }
            }
            switch stage {
            case .choosing: choosing.transition(.opacity)
            case .exporting(let done, let total): exporting(done: done, total: total).transition(.opacity)
            case .finished(let result, let total): finished(result, total: total).transition(.opacity)
            }
        }
        .padding(20)
        .frame(width: 460)
        .animation(Motion.quick, value: stage)
        .interactiveDismissDisabled(work != nil)
    }

    @ViewBuilder private var choosing: some View {
        List(request.items) { item in
            Toggle(isOn: Binding(get: { selection.contains(item.id) }, set: { on in
                if on { selection.insert(item.id) } else { selection.remove(item.id) }
            })) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).lineLimit(1).truncationMode(.middle)
                        Text(item.date).font(.caption).foregroundStyle(.secondary)
                        if let note = item.notes.message(for: format) {
                            Text(note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    if let duration = item.duration {
                        Text(duration).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .toggleStyle(.checkbox)
            .padding(.vertical, 2)
            .listRowSeparator(.hidden)
            .accessibilityLabel(item.title)
            .accessibilityHint([item.date, item.duration, item.notes.message(for: format)].compactMap { $0 }.joined(separator: ", "))
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
        .clipShape(.rect(cornerRadius: Radius.group))
        // As tall as the transcripts need, between room for four of them and for seven.
        .frame(height: min(320, max(200, CGFloat(request.items.count) * 44 + 12)))
        .overlay {
            if request.items.isEmpty { Text(L("No Transcripts")).foregroundStyle(.secondary) }
        }
        .accessibilityLabel(L("Transcripts"))
        if let notice = request.notes(for: selection, format: format) {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Picker(L("Format"), selection: $format) {
                ForEach(ExportFormat.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
            Spacer()
            Button(L("Cancel"), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(L("Export…"), action: export)
                .keyboardShortcut(.defaultAction)
                .disabled(selection.isEmpty)
        }
    }

    private func exporting(done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ProgressView(value: Double(done), total: Double(max(1, total))) {
                Text(L("Exporting %@ of %@", String(min(total, done + 1)), String(total))).monospacedDigit()
            }
            .accessibilityValue(L("%@ of %@", String(done), String(total)))
            HStack {
                Spacer()
                Button(L("Stop")) { work?.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func finished(_ result: TranscriptExport.BatchResult, total: Int) -> some View {
        let complete = result.files.count == total
        return VStack(spacing: 16) {
            VStack(spacing: 8) {
                if complete {
                    DrawnCheckmark().font(.largeTitle).foregroundStyle(.green)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                }
                Text(complete ? L("%@ Exported", String(total)) : L("%@ of %@ Exported", String(result.files.count), String(total)))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                if let exportedNotes {
                    Text(exportedNotes).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if !result.failed.isEmpty {
                    Text(L("Couldn't export %@: %@",
                           result.failed.prefix(5).formatted(.list(type: .and).locale(InterfaceLanguage.current.locale)) + (result.failed.count > 5 ? "…" : ""),
                           result.reason?.text ?? ""))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            HStack {
                Spacer()
                if !result.files.isEmpty {
                    Button(L("Show in Finder")) { model.showInFinder(result.files) }
                }
                Button(L("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func export() {
        let ids = request.items.map(\.id).filter(selection.contains)
        // A live record may have changed while the sheet was open. The final panel and the writer
        // use exactly the same snapshot and format, even if new text arrives while choosing a folder.
        let chosen = model.exportRecords(ids)
        let format = format
        let notes = chosen.reduce(into: ExportNotes()) { $0.formUnion(ExportNotes($1)) }.message(for: format)
        guard let folder = model.chooseExportFolder(message: notes) else { return }
        exportedNotes = notes
        stage = .exporting(done: 0, total: ids.count)
        work = Task {
            let result = await model.writeExport(chosen, format: format, into: folder) { done in
                if case .exporting(let shown, let total) = stage, done > shown { stage = .exporting(done: done, total: total) }
            }
            stage = .finished(result, total: ids.count)
            work = nil
        }
    }
}
