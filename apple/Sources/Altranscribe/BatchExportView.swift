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
    }
    let id = UUID()
    let items: [Item]
    let selection: Set<UUID>

    init(records: [TranscriptRecord], selection: Set<UUID>) {
        items = records.map { record in
            Item(id: record.id, title: record.title, date: Localization.date(record.createdAt),
                 duration: record.duration > 0 ? durationText(record.duration) : nil)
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
                    Button(allSelected ? L("Deselect All") : L("Select All")) {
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
            .accessibilityHint([item.date, item.duration].compactMap { $0 }.joined(separator: ", "))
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
        guard let folder = model.chooseExportFolder() else { return }
        let ids = request.items.map(\.id).filter(selection.contains)
        stage = .exporting(done: 0, total: ids.count)
        work = Task {
            let result = await model.export(ids, format: format, into: folder) { done in
                if case .exporting(let shown, let total) = stage, done > shown { stage = .exporting(done: done, total: total) }
            }
            stage = .finished(result, total: ids.count)
            work = nil
        }
    }
}
