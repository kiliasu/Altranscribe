import SwiftUI
import AltranscribeCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var model: AppModel?
    private var pendingFiles: [URL] = []
    private var showMainWindow: (() -> Void)?

    /// Launch Services may deliver the whole selection before the first window has appeared.
    func connect(_ model: AppModel, showMainWindow: @escaping () -> Void) {
        self.showMainWindow = showMainWindow
        guard self.model == nil else { return }
        // Finish the first view update before publishing the launch selection. During
        // onAppear the detail can update before the lazy sidebar subscribes to it.
        // Keep collecting open events until both can observe the same transition.
        DispatchQueue.main.async { [weak self, weak model] in
            guard let self, let model, self.model == nil else { return }
            self.model = model
            guard !self.pendingFiles.isEmpty else { return }
            let files = self.pendingFiles
            self.pendingFiles.removeAll()
            model.addFiles(files)
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        guard let model else {
            pendingFiles.append(contentsOf: files)
            return
        }
        model.addFiles(files)
        showMainWindow?()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppAppearance.apply(UserDefaults.standard.string(forKey: "appearance") ?? "system", animated: false)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }
    @objc private func willSleep(_ notification: Notification) { model?.systemWillSleep() }
    @objc private func didWake(_ notification: Notification) { model?.systemDidWake() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if !model.busy {
            guard let download = model.downloadTask else { return .terminateNow }
            model.cancelDownload()
            Task {
                await download.value
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = L("Quit and stop the current task?")
        alert.informativeText = L("The text so far is kept.")
        alert.addButton(withTitle: L("Keep Working"))
        alert.addButton(withTitle: L("Stop and Quit"))
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        model.stopForQuit()
        let download = model.downloadTask
        model.cancelDownload()
        Task {
            await download?.value
            while model.busy { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Only the main window presents the source or the file list. Settings and a closed
/// main window must not start capturing from the page that happened to be open last.
private struct StartTranscriptionCommand: View {
    @FocusedValue(AppModel.self) private var model

    var body: some View {
        Button(L("Start Transcription")) { model?.startTranscription() }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model?.startAction == nil)
    }
}

@main struct AltranscribeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("transcriptTextSize") private var textSize = 15.0

    init() {
        Self.updateSystemLanguage(UserDefaults.standard.string(forKey: InterfaceLanguage.preferenceKey) ?? "system")
    }
    private static func updateSystemLanguage(_ value: String) {
        if value == "system" { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
        else if let language = InterfaceLanguage(rawValue: value) {
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    private var selectedTranscript: UUID? {
        if case .transcript(let id) = model.destination { return id }
        return nil
    }
    private func selectedRecord() -> TranscriptRecord? {
        selectedTranscript.flatMap { id in model.records.first { $0.id == id } }
    }

    var body: some Scene {
        Window(L("Altranscribe"), id: "main") {
            ContentView(model: model)
                .id(interfaceLanguage)
                .environment(\.locale, InterfaceLanguage.current.locale)
                .focusedSceneValue(model)
                .onAppear {
                    delegate.connect(model) { [openWindow] in openWindow(id: "main") }
                }
        }
        .defaultSize(width: 1240, height: 800)
        .windowResizability(.contentMinSize)
        .onChange(of: interfaceLanguage) { _, value in
            Self.updateSystemLanguage(value)
            model.captions?.updateLanguage()
        }
        .onChange(of: appearance) { _, value in AppAppearance.apply(value) }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L("Import Audio or Video…")) { model.chooseFiles() }
                    .keyboardShortcut("o")
            }
            // The selected transcript's commands, as its toolbar and the sidebar's menu offer them. They are
            // enabled by which transcript is selected; its text, which changes with every word of a running
            // session, is only looked up when a command is chosen.
            CommandGroup(replacing: .saveItem) {
                Button(L("Copy Transcript")) { if let record = selectedRecord() { model.copy(record) } }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(selectedTranscript == nil)
                Menu(L("Export")) {
                    ForEach(ExportFormat.allCases) { format in
                        Button(format.title + "…") { if let record = selectedRecord() { model.export(record, format: format) } }
                    }
                }
                .disabled(selectedTranscript == nil)
                Button(L("Export Multiple…")) { model.chooseBatchExport() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button(L("Get Info")) { model.showsInfo.toggle() }
                    .keyboardShortcut("i")
                    .disabled(selectedTranscript == nil)
                Button(L("Rename…")) { model.renamingRecordID = selectedTranscript }
                    .disabled(selectedTranscript == nil || model.busy)
                Button(L("Summarize")) { if let record = selectedRecord() { model.postProcess(record, summary: true) } }
                    .disabled(selectedTranscript == nil || model.busy)
                Menu(L("Translate To")) {
                    ForEach(AppSettings.languages.filter { $0.0 != "auto" }, id: \.0) { language in
                        Button(language.1) {
                            if let record = selectedRecord() { model.postProcess(record, summary: false, into: language.0) }
                        }
                    }
                }
                .disabled(selectedTranscript == nil || model.busy)
                Divider()
                // No shortcut: ⌘⌫ belongs to the text being edited, a title or the search. The Delete key
                // deletes the transcript selected in the sidebar.
                Button(L("Delete Transcript…")) { model.pendingDeletion = selectedTranscript }
                    .disabled(selectedTranscript == nil || model.busy)
            }
            // There is no help book; the Help menu keeps its search field.
            CommandGroup(replacing: .help) { }
            CommandGroup(before: .toolbar) {
                Button(L("Live")) { model.destination = .live }
                    .keyboardShortcut("1")
                Button(L("Files")) { model.destination = .files }
                    .keyboardShortcut("2")
                Divider()
                Button(L("Make Text Bigger")) { textSize = min(28, textSize + 1) }
                    .keyboardShortcut("+")
                Button(L("Make Text Smaller")) { textSize = max(11, textSize - 1) }
                    .keyboardShortcut("-")
                Button(L("Make Text Normal Size")) { textSize = 15 }
                    .keyboardShortcut("0")
                Divider()
            }
            SidebarCommands()
            CommandMenu(L("Transcription")) {
                StartTranscriptionCommand()
                Button(L("Pause / Resume")) { model.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.phase != .recording && model.phase != .paused)
                Button(L("Stop and Save")) { model.stopAndSave() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.phase != .recording && model.phase != .paused)
                Divider()
                // The options of the next session, on the page it starts from.
                Button(L("Options…")) {
                    if case .transcript = model.destination { model.destination = .live }
                    model.showsOptions = true
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(model.busy || (model.destination == .files && !model.hasSessionOptions(live: false)))
                Toggle(L("Captions"), isOn: $model.captionsVisible)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
            }
        }
        Settings {
            SettingsView(model: model)
                .id(interfaceLanguage)
                .environment(\.locale, InterfaceLanguage.current.locale)
        }
    }
}
