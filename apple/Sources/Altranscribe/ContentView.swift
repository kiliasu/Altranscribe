import SwiftUI
import AltranscribeCore

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        // The window has to hold the sidebar's width twice and the least the detail column asks for. When
        // that came to more than the window's minimum size below, AppKit looped through Update Constraints
        // passes and stopped the app. So the detail column asks for nothing; its pages are laid out for the
        // 590 points left beside the widest sidebar (860 − 270).
        NavigationSplitView {
            Sidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 270)
        } detail: {
            // Pages give way to one another the way the welcome page gives way to a transcript.
            ZStack {
                detail
                    .id(model.destination ?? .live)
                    .transition(.page)
            }
            .animation(Motion.content, value: model.destination)
            // A saved transcript's work keeps running when the reader scrolls or changes pages.
            // Reserve space below the toolbar and leave each page's bottom controls alone.
            .safeAreaInset(edge: .top, spacing: 0) {
                if let id = model.postProcessingID {
                    PostProcessingBar(model: model, id: id)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .tint(Color.ink)
        .frame(minWidth: 860, minHeight: 560)
        .modifier(ErrorAlert(model: model))
        .confirmationDialog(L("Delete this transcript?"),
                            isPresented: Binding(get: { model.pendingDeletion != nil }, set: { if !$0 { model.pendingDeletion = nil } }),
                            presenting: model.pendingDeletion) { id in
            Button(L("Delete"), role: .destructive) { model.deleteRecord(id) }
        } message: { id in Text(deletionMessage(model.records.first { $0.id == id })) }
        .sheet(item: $model.batchExport) { BatchExportView(model: model, request: $0) }
        .onChange(of: model.settings) { _, _ in model.saveSettings() }
        .task {
            await model.prepareRecordingLocation()
            await model.restoreFileDurations()
        }
        .task(id: model.settings.appleSpeechLocale + model.settings.speechProvider.rawValue) {
            if model.settings.speechProvider == .appleSpeech { await model.refreshAppleSpeech() }
        }
        // Whether the services in use have a key, again whenever one changes or a key is saved or removed.
        .task(id: [model.settings.speechProvider.rawValue, model.settings.speechEndpoint, model.settings.textProvider.rawValue,
                   model.settings.textEndpoint]) {
            await model.refreshSavedKeys()
            for await _ in NotificationCenter.default.notifications(named: KeychainStore.changed) { await model.refreshSavedKeys() }
        }
    }

    /// What deleting removes, and where it goes, in one sentence: the Trash for the person's own library.
    private func deletionMessage(_ record: TranscriptRecord?) -> String {
        let trash = model.paths.trashesDeletedFiles
        if let record, record.hasRecording == true && !record.hasManagedRecording {
            return L(trash ? "The transcript moves to the Trash. The audio is kept because its source could not be verified."
                           : "This deletes the transcript. Audio with an unverified source is kept.")
        }
        if let record, record.hasManagedRecording {
            // Audio on a drive that is not connected cannot be moved or removed; say so instead of promising it.
            guard FileManager.default.fileExists(atPath: model.paths.recording(record).path) else {
                return L(trash ? "The transcript moves to the Trash; its recording can't be reached and stays where it is."
                               : "This deletes the transcript; its recording can't be reached and stays where it is.")
            }
            return L(trash ? "The transcript and its saved audio move to the Trash." : "This deletes the transcript and its saved audio.")
        }
        if record?.source == .file {
            return L(trash ? "The transcript moves to the Trash; the original file is kept." : "This deletes the transcript; the original file is kept.")
        }
        return L(trash ? "The transcript moves to the Trash." : "This deletes the transcript.")
    }

    @ViewBuilder private var detail: some View {
        switch model.destination ?? .live {
        case .live: LiveView(model: model)
        case .files: FilesView(model: model)
        case .transcript(let id): TranscriptDestination(model: model, id: id).id(id)
        }
    }
}

/// The progress and controls belong to the task, even when another transcript is on screen.
private struct PostProcessingBar: View {
    let model: AppModel
    let id: UUID

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(model.status.text)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .rollingNumbers(model.status.text)
            Spacer(minLength: 0)
            if model.destination != .transcript(id) {
                Button(L("Open Transcript")) { model.destination = .transcript(id) }
            }
            Button(L("Cancel")) { model.cancel() }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: Measure.column)
        .background(.fill.quaternary, in: .rect(cornerRadius: Radius.group))
        .padding(.horizontal, 32)
        .padding(.vertical, 4)
    }
}

/// Only the active window picks up a pending error. The alert then owns focus itself.
struct ErrorAlert: ViewModifier {
    let model: AppModel
    @State private var windowID = UUID()
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        let shown = model.presentedError.flatMap { $0.window == windowID ? $0 : nil }
        let isPresented = Binding(get: { shown != nil }, set: { visible in
            if !visible, let shown { model.dismissError(shown.id) }
        })
        content
            .onChange(of: appearsActive && model.canPresentError, initial: true) { _, ready in
                if ready { model.presentError(in: windowID) }
            }
            .onDisappear { model.releaseError(from: windowID) }
            .alert(shown?.message.text ?? "", isPresented: isPresented, presenting: shown?.message) { message in
                if let permission = CapturePermission.named(by: message) {
                    Button(L("Open System Settings")) { NSWorkspace.shared.open(permission.settings) }
                    Button(L("Cancel"), role: .cancel) {}
                } else if message == LocalizedText("Translation or summary needs a text model.") {
                    Button(L("Text Settings…")) {
                        model.settingsPage = .text
                        openSettings()
                    }
                    Button(L("Cancel"), role: .cancel) {}
                } else {
                    Button(L("OK"), role: .cancel) {}
                }
            }
    }
}

/// A saved transcript's page. A session that is running changes the records with every recognized word;
/// looking the record up here keeps those changes from re-evaluating the whole window.
private struct TranscriptDestination: View {
    let model: AppModel
    let id: UUID
    var body: some View {
        if let record = model.records.first(where: { $0.id == id }) {
            TranscriptPage(model: model, record: record)
        } else {
            ContentUnavailableView(L("No Transcript Selected"), systemImage: "text.page")
        }
    }
}

/// A file a transcript keeps, and the way to it in Finder.
struct FileRow: View {
    let title: String
    let url: URL
    var body: some View {
        LabeledContent(title) {
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                Image(systemName: "magnifyingglass.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(L("Show in Finder"))
            .accessibilityLabel(L("Show in Finder"))
        }
    }
}
