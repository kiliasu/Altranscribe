import SwiftUI
import AltranscribeCore

struct FilesView: View {
    @Bindable var model: AppModel
    @AppStorage("showInspector") private var showInspector = true
    @State private var targeted = false

    var body: some View {
        // The drop zone hands over to the queue when the first file arrives, and returns when the last leaves.
        // While the queue works on a file, the page shows its progress and the text it is producing.
        ZStack {
            if model.queue.isEmpty {
                DropTarget { model.chooseFiles() }
                    .transition(.page)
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
        // A plain inset, as on the live page: the queue fades out under the bar instead.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.queue.isEmpty {
                VStack(spacing: 8) {
                    FilesBlocker(model: model)
                    QueueBar(model: model)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
        }
        .animation(Motion.content, value: model.queue.isEmpty)
        .animation(Motion.content, value: model.fileRun?.recordID)
        .animation(Motion.quick, value: targeted)
        .navigationTitle(L("Files"))
        .toolbar {
            ToolbarItem {
                Button { model.chooseFiles() } label: { Label(L("Add Files…"), systemImage: "plus") }
                    .help(L("Add Files…") + " ⌘O")
            }
            ToolbarSpacer(.fixed)
            InspectorToggle(isPresented: $showInspector)
        }
    }
}

/// The notice above the queue's bar, while files wait and the queue is not running.
private struct FilesBlocker: View {
    let model: AppModel
    private var blocker: Blocker? {
        guard !model.busy, model.queue.contains(where: { $0.status == .waiting }) else { return nil }
        return model.blocker(live: false)
    }
    var body: some View {
        let blocker = blocker
        ZStack {
            if let blocker { BlockerNotice(blocker: blocker, model: model).transition(.rise) }
        }
        .animation(Motion.content, value: blocker)
    }
}

/// The files in the order they will be transcribed, on the same edges and measure as the transcripts.
private struct QueueList: View {
    let model: AppModel
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().padding(.leading, 44) }
                    QueueRow(model: model, item: item)
                }
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
        .contentMargins(.top, 24, for: .scrollContent)
        .contentMargins(.bottom, 32, for: .scrollContent)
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

/// The file the queue is working on: a fixed progress panel over the transcript as it is produced.
private struct FileProgressPage: View {
    let model: AppModel
    let run: FileRun
    let record: TranscriptRecord

    var body: some View {
        VStack(spacing: 0) {
            FileProgressPanel(model: model, run: run, record: record)
                .frame(maxWidth: 680)
                .padding(.horizontal, 32)
                .padding(.top, 20)
                // The text below fades in a little way under the panel rather than right at its edge.
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
            TranscriptScroll(record: record, live: LiveState(run.stage)) { _ in EmptyView() }
        }
    }
}

/// The file the queue is working on: its name and place in the queue, how far it has got, and what it is doing
/// with the time it needs. Content layer: a standard fill in the grouped radius, system progress, no glass.
private struct FileProgressPanel: View {
    let model: AppModel
    let run: FileRun
    let record: TranscriptRecord

    private var fraction: Double { run.duration > 0 ? min(1, run.processed / run.duration) : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(run.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                if model.queue.count > 1, let index = model.queue.firstIndex(where: { $0.status == .processing }) {
                    Text(L("%@ of %@", String(index + 1), String(model.queue.count)))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if run.duration > 0 {
                ProgressView(value: fraction).animation(Motion.content, value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(stageTitle).contentTransition(.opacity)
                Spacer(minLength: 12)
                TimelineView(.periodic(from: run.started, by: 1)) { context in
                    Text(timeLeft(at: context.date) ?? "")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
        .animation(Motion.quick, value: run.stage)
    }

    private var stageTitle: String {
        switch run.stage {
        case .transcribing: L("Transcribing")
        case .translating: L("Translating")
        case .summarizing: L("Summarizing")
        }
    }

    /// The time left, once there is enough to go on.
    private func timeLeft(at now: Date) -> String? {
        let measured = run.updated.timeIntervalSince(run.started)
        guard run.duration > 0, run.stage != .summarizing, run.processed >= 5, measured >= 1 else { return nil }
        let speed = run.processed / measured
        let left = max(0, run.duration - run.processed) / speed - now.timeIntervalSince(run.updated)
        return left >= 1 ? L("About %@ left", durationText(left)) : nil
    }
}

/// The empty files page: what it takes, and the button that brings it in. Files dropped anywhere on the page arrive too.
private struct DropTarget: View {
    let choose: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HeroSymbol(name: "tray.and.arrow.down")
                Text(L("Drop Audio or Video"))
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Button(L("Choose Files…"), action: choose)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .padding(.top, 8)
            }
            // Sits a little above the middle, where the eye expects it, as on the live page.
            .padding(.top, 40)
            .padding(.bottom, 88)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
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
                    Text(error.text).font(.caption).foregroundStyle(.red).lineLimit(2).transition(.opacity)
                } else if item.status == .cancelled {
                    Text(L("Stopped")).font(.caption).foregroundStyle(.secondary).transition(.opacity)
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
            if item.status == .failed || item.status == .cancelled {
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
        if item.status == .failed || item.status == .cancelled {
            Button(L("Retry")) { model.retryQueued(item.id) }.disabled(model.queueRunning).transition(.pop)
        }
        let removing = hovering && !model.queueRunning
        ZStack {
            Group {
                switch item.status {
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

/// File progress and actions share the same native bottom-bar layout as live capture.
/// The queue's actions, at the trailing edge of the same bar the live page has. The rows, the sidebar's badge
/// and the progress panel already say how far the queue is.
private struct QueueBar: View {
    @Bindable var model: AppModel

    var body: some View {
        let waiting = model.queue.contains { $0.status == .waiting }
        let completed = model.queue.contains { $0.status == .completed }
        BarLayout {
            HStack(spacing: 0) { }
            HStack {
                if model.queueRunning {
                    Button(L("Stop"), systemImage: "stop.fill") { model.cancel() }
                } else {
                    if completed {
                        Button(L("Clear Completed")) { model.clearCompletedQueue() }
                    }
                    Button(L("Start"), systemImage: "play.fill") { model.startQueue() }
                        .buttonStyle(.glassProminent)
                        .tint(.accentColor)
                        .disabled(model.busy || !model.canStart(live: false) || !waiting)
                }
            }
        }
        .controlSize(.large)
        // The bar floats over content in the control layer, so its controls are Liquid Glass.
        .buttonStyle(.glass)
    }
}

/// A failed file's mark shakes once when the failure happens, the way a rejected password field does.
private struct FailureMark: View {
    var animated: Bool
    @State private var attempts = 0
    var body: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .foregroundStyle(.red)
            .symbolEffect(.wiggle, value: attempts)
            .onAppear { if animated { attempts += 1 } }
    }
}
