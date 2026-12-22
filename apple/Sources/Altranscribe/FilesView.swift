import SwiftUI
import AltranscribeCore

struct FilesView: View {
    @Bindable var model: AppModel
    @State private var targeted = false

    var body: some View {
        // The start page hands over to the queue when the first file arrives, and returns when the last leaves.
        // While the queue works on a file, the page shows the text it is producing.
        ZStack {
            if model.queue.isEmpty {
                FilesHome(model: model).transition(.page)
            } else if model.queueRunning, let run = model.fileRun {
                FileProgress(model: model, run: run)
                    .id(run.recordID)
                    .transition(.page)
            } else {
                QueueList(model: model).transition(.page)
            }
        }
        // The whole page takes files. It shows that it will only while something is dragged over it.
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: Radius.region)
                    .fill(Color.rowHover)
                    .strokeBorder(Color.primary.opacity(0.35), lineWidth: 1.5)
                    .padding(8)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            model.addFiles(urls)
            return !urls.isEmpty
        } isTargeted: { targeted = $0 }
        // A plain inset, as on the live page: the queue fades out under the panel instead.
        .safeAreaInset(edge: .bottom, spacing: 0) { FilesDock(model: model) }
        .animation(Motion.content, value: model.queue.isEmpty)
        .animation(Motion.content, value: model.fileRun?.recordID)
        .animation(Motion.quick, value: targeted)
        .navigationTitle(L("Files"))
        .toolbar(removing: .title)
    }
}

/// The foot of the files page: the bar files are added and started from, and the transport in its place while the
/// queue runs.
private struct FilesDock: View {
    let model: AppModel
    var body: some View {
        ZStack {
            if model.queueRunning {
                FilesTransport(model: model).docked().transition(.swap)
            } else {
                CaptureBar(model: model, live: false).docked().transition(.swap)
            }
        }
        .animation(Motion.content, value: model.queueRunning)
    }
}

/// The files in the order they will be transcribed, on the same edges and measure as the transcripts.
private struct QueueList: View {
    let model: AppModel
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider() }
                    QueueRow(model: model, item: item)
                }
                if !model.queueRunning, model.queue.contains(where: \.isClearable) {
                    Button(L("Clear Completed")) { model.clearCompletedQueue() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.top, 12)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: Measure.column)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .contentMargins(.top, 24, for: .scrollContent)
        // Clear of the notice that can stand above the bar's end.
        .contentMargins(.bottom, 64, for: .scrollContent)
        .fadesUnderBars()
        .animation(Motion.content, value: model.queue.map(\.id))
    }
}

/// Looks the file's transcript up here, so the text it gains re-evaluates this page and not the
/// files page's bar, title and toolbar around it.
private struct FileProgress: View {
    let model: AppModel
    let run: FileRun
    var body: some View {
        if let record = model.records.first(where: { $0.id == run.recordID }) {
            FileProgressPage(model: model, run: run, record: record)
        } else {
            QueueList(model: model)
        }
    }
}

/// The file the queue is working on: its text as it is produced. Its progress is in the panel below.
private struct FileProgressPage: View {
    let model: AppModel
    let run: FileRun
    let record: TranscriptRecord

    var body: some View {
        TranscriptScroll(record: record, live: LiveState(run.stage)) { _ in EmptyView() }
    }
}

private struct QueueRow: View {
    let model: AppModel
    let item: QueuedFile
    @State private var hovering = false
    /// Marks only celebrate what finishes while the row is on screen, not work that was already done.
    @State private var initialStatus: QueueStatus

    init(model: AppModel, item: QueuedFile) {
        self.model = model
        self.item = item
        _initialStatus = State(initialValue: item.status)
    }

    /// A retry of the missing text is under way: until it ends, the row does not call the text incomplete.
    private var retrying: Bool { item.recordID.map(model.isWorking(on:)) ?? false }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // A second line only when there is something to say: the length while waiting, the progress
                // while running, what went wrong.
                if item.status == .processing {
                    ProgressView(value: item.progress)
                        .controlSize(.small)
                        .animation(Motion.content, value: item.progress)
                        .transition(.opacity)
                } else if let error = item.error {
                    Text(error.text).font(.caption).foregroundStyle(.secondary).lineLimit(2).transition(.opacity)
                } else if let message = item.gaps.message, !retrying {
                    Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if item.status == .cancelled {
                    Text(L("Stopped")).font(.caption).foregroundStyle(.secondary).transition(.opacity)
                } else if item.status == .waiting, model.restartsFile(item) {
                    Text(L("Starts from the beginning")).font(.caption).foregroundStyle(.secondary)
                } else if item.status == .waiting, let duration = item.duration {
                    Text(durationText(duration)).font(.caption).foregroundStyle(.secondary).monospacedDigit().transition(.opacity)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 8)
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .animation(Motion.content, value: item.status)
        .animation(Motion.quick, value: hovering)
        .contextMenu {
            if let id = item.recordID {
                Button(L("Open Transcript"), systemImage: "text.page") { model.destination = .transcript(id) }
            }
            Button(L("Show in Finder"), systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            }
            if let recordID = item.recordID, !item.gaps.isEmpty {
                Button(L("Retry Text Tasks"), systemImage: "arrow.clockwise") { model.retryTextTasks(recordID) }
                    .disabled(model.busy)
            } else if item.status == .failed || item.status == .cancelled {
                Button(L("Retry"), systemImage: "arrow.clockwise") { model.retryQueued(item.id) }
                    .disabled(model.queueRunning)
            }
            Divider()
            Button(L("Remove from Queue"), systemImage: "xmark") { model.removeQueued(item.id) }
                .disabled(model.queueRunning)
        }
    }

    /// The row's actions, then one place that holds its outcome, or the way to remove it while the pointer is on the row.
    @ViewBuilder private var trailing: some View {
        if let id = item.recordID, item.status != .processing {
            Button(L("Open")) { model.destination = .transcript(id) }.transition(.pop)
        }
        if let recordID = item.recordID, !item.gaps.isEmpty {
            Button(L("Retry")) { model.retryTextTasks(recordID) }
                .help(L("Retry Text Tasks")).disabled(model.busy).transition(.pop)
        } else if item.status == .failed || item.status == .cancelled {
            Button(L("Retry")) { model.retryQueued(item.id) }.disabled(model.queueRunning).transition(.pop)
        }
        let removing = hovering && !model.queueRunning
        ZStack {
            Group {
                switch item.status {
                case .completed where !item.gaps.isEmpty:
                    if !retrying { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                case .completed: DrawnCheckmark(animated: initialStatus != .completed).foregroundStyle(.green)
                case .failed: FailureMark(animated: initialStatus != .failed).transition(.pop)
                default: EmptyView()
                }
            }
            .opacity(removing ? 0 : 1)
            Button { model.removeQueued(item.id) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .help(L("Remove from Queue"))
                .accessibilityLabel(L("Remove from Queue"))
                .opacity(removing ? 1 : 0)
                .allowsHitTesting(removing)
                .disabled(model.queueRunning)
        }
        .font(.title3)
        .frame(width: 22)
    }

}

/// A failed file's mark shakes once when the failure happens, the way a rejected password field does.
private struct FailureMark: View {
    var animated: Bool
    @State private var attempts = 0
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
            .symbolEffect(.wiggle, value: attempts)
            .onAppear { if animated { attempts += 1 } }
    }
}
