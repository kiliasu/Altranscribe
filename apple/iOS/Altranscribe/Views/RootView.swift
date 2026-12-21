import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import AltranscribeCore

/// What the app shows as a sheet; one at a time.
enum AppSheet: Identifiable, Equatable {
    case vocabulary, settings, apiKey, recentlyDeleted
    /// A transcript's Info, from the library's menu.
    case info(UUID)
    var id: String {
        switch self {
        case .vocabulary: "vocabulary"
        case .settings: "settings"
        case .apiKey: "apiKey"
        case .recentlyDeleted: "recentlyDeleted"
        case .info(let id): "info-" + id.uuidString
        }
    }
}

/// The library and the transcript it leads to — a stack on a narrow screen, the system's split view on a wide one —
/// and the running session in front of them: a full-screen page on a narrow screen, the whole window on a wide one.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("selection") private var storedSelection = ""
    @SceneStorage("libraryHidden") private var libraryHidden = false
    @State private var selection: UUID?
    @State private var columns = NavigationSplitViewVisibility.doubleColumn
    @State private var columnsBeforeSession: NavigationSplitViewVisibility?
    /// Whether the session screen is what the person is looking at.
    @State private var sessionInFront = false
    /// The transcript a session just saved, opened once the session has ended and the library lists it.
    @State private var landing: UUID?
    /// The last saved transcript already landed on, so each is opened once.
    @State private var landed: UUID?
    /// What the detail showed before a session took the window on a wide screen, to show again if nothing was saved.
    @State private var selectionBeforeSession: UUID?
    @State private var sheet: AppSheet?
    /// What saving the key the sheet asks for leads to: a session when Record asked, a summary when Summarize did.
    @State private var afterKey = AppModel.KeyFollowUp.start
    /// The window's width, read off the split view that spans it.
    @State private var windowWidth: CGFloat = .zero
    @State private var importing = false
    @State private var pickingPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var restored = false
    /// The words a search found, for the transcript opened from its results.
    @State private var reveal: SearchReveal?
    @State private var searchShown = false
    /// The words in the library's search field, kept here so they outlast the split view being made again.
    @State private var query = ""
    /// The transcript opened only because the window widened to two columns, closed again if it narrows back.
    @State private var autoSelected: UUID?
    @State private var findRequests = 0
    @State private var deleteRequests = 0
    /// A dialog of the library's or the page's own is up: the menu bar waits for it.
    @State private var libraryDialog = false
    @State private var pageDialog = false
    /// The session shown as captions, over everything, in the one cover: it stays through a change of width.
    @State private var captions = false
    /// The system's appearance, outside the cover: what the cover goes back to when its captions close.
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var namespace

    private var regular: Bool { sizeClass == .regular }
    /// A session that has begun listening and isn't over yet.
    private var running: Bool { model.isCapturing || model.phase == .finishing }

    var body: some View {
        // The split view is the system's own: default style and column widths, a sidebar list, no backgrounds. On
        // iPadOS 27.0 that draws the sidebar as a full-height material column.
        NavigationSplitView(columnVisibility: $columns) {
            LibraryView(regular: regular, selection: $selection, reveal: $reveal, searchShown: $searchShown,
                        query: $query, findRequests: findRequests, dialogUp: $libraryDialog, sheet: $sheet,
                        bottomControl: libraryBottom, windowWidth: windowWidth, picking: importing || pickingPhotos,
                        start: start, vocabulary: showVocabulary, pickFiles: pickFiles, pickPhotos: pickPhotos,
                        openSession: showSession,
                        namespace: namespace)
                .readsLayoutMetrics()
        } detail: {
            NavigationStack { detail }
                .readsLayoutMetrics()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        // Made again when an iPad window changes between one column and two: the sidebar's search field and title
        // follow the width only when the split view is first made. What is shown and searched for is kept here. A
        // phone turned on its side keeps its split view: there the reading place matters more.
        .id(UIDevice.current.userInterfaceIdiom == .pad ? regular : true)
        .fullScreenCover(isPresented: coverShown, onDismiss: land) {
            Group {
                if captions {
                    CaptionsView(close: closeCaptions)
                        .transition(.opacity)
                } else {
                    NavigationStack {
                        SessionView(collapse: { sessionInFront = false }, openCaptions: openCaptions)
                    }
                    .navigationTransition(.zoom(sourceID: SessionTransition.id, in: namespace))
                }
            }
            // What goes wrong while the cover is up is said over it: the window behind it can't show an alert.
            .modifier(AlertPresenter(model: model))
            .animation(.smooth(duration: 0.3), value: captions)
            // Captions are light on black in either appearance, status bar and menus too. Named both ways: a
            // preference that is only taken away doesn't come undone.
            .preferredColorScheme(captions ? .dark : colorScheme)
            .readsLayoutMetrics()
            .environment(model)
        }
        // The screen stays on while the session or its captions are in front.
        .onChange(of: running && (sessionInFront || captions), initial: true) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .sheet(item: $sheet, content: sheetContent)
        // What the menu bar and a keyboard reach in this window — Import through the system's Open, the one window's.
        .focusedSceneValue(\.windowActions, windowActions)
        .onChange(of: canImport, initial: true) { _, can in offerImport(can) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await model.importFiles(urls) } }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            // Each video shows as a row at once and is fetched in its turn — from iCloud, if it lives there; its sound
            // is what is transcribed.
            let sources = items.map { item in
                AppModel.ImportSource.fetched(title: T("Video"), extension: "mov") {
                    guard let media = try await item.loadTransferable(type: DroppedMedia.self) else {
                        throw AppError("Choose another file; this one couldn't be opened.")
                    }
                    return media.url
                }
            }
            Task { await model.importFiles(sources) }
        }
        .modifier(AlertPresenter(model: model, active: sheet == nil && !coverShown.wrappedValue))
        .onChange(of: selection) { _, id in
            storedSelection = id?.uuidString ?? ""
            // Picking a transcript on a wide screen puts the running session in its bar.
            if id != nil, regular, sessionInFront { sessionInFront = false }
        }
        // Only a wide window's choice is kept: in one column the split view sets its own.
        .onChange(of: columns) { _, columns in if !running && regular { libraryHidden = columns == .detailOnly } }
        .onChange(of: regular) { _, regular in
            guard !running else { return }
            guard regular else {
                // Back to one column: a transcript opened only for the width goes, and the library is in front again.
                if let autoSelected, selection == autoSelected { selection = nil }
                autoSelected = nil
                return
            }
            // Widened from one column to two. With the library in front, it stays in view beside the newest transcript,
            // as at launch; with a transcript open, the columns are as they were last chosen.
            let showLibrary = selection == nil || !libraryHidden
            if selection == nil {
                selection = model.records.max { $0.createdAt < $1.createdAt }?.id
                autoSelected = selection
            }
            // After the split view has settled into two columns, which sets its own visibility on the way.
            Task {
                try? await Task.sleep(for: .milliseconds(350))
                withAnimation { columns = showLibrary ? .doubleColumn : .detailOnly }
            }
        }
        .onChange(of: selection) { _, id in if id != autoSelected { autoSelected = nil } }
        .onChange(of: model.phase) { old, new in phaseChanged(from: old, to: new) }
        .onChange(of: model.keyRequest) { _, request in if request != nil { askForKey() } }
        .onOpenURL { url in
            if url == SessionLink.url {
                showSession()
            } else if url.isFileURL {
                // Opened in Altranscribe from Files or a share sheet.
                model.offerFiles([url])
            }
        }
        .onChange(of: model.recordIDs) { _, ids in if let selection, !ids.contains(selection) { self.selection = nil } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // Back from Settings, perhaps with the microphone allowed.
                model.refreshPermissions()
                model.retryGaps()
                model.resumeFiles()
            } else if phase == .background {
                model.saveNow()
            }
        }
        .onAppear(perform: restore)
        .task {
            await model.refreshKeys()
            await model.refreshAppleSpeech()
            model.retryGaps()
            model.resumeFiles()
            if model.keyRequest != nil { askForKey() }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "AltranscribeDemoAutostart") {
                start()
                let stopAfter = UserDefaults.standard.double(forKey: "AltranscribeDemoStopAfter")
                if stopAfter > 0 {
                    try? await Task.sleep(for: .seconds(stopAfter))
                    model.stop()
                }
            }
            #endif
        }
        .sensoryFeedback(trigger: model.phase, phaseFeedback)
        .sensoryFeedback(.success, trigger: model.savedSessions)
    }

    // MARK: What shows where

    @ViewBuilder private var detail: some View {
        if regular && sessionInFront && running {
            SessionView(collapse: nil, openCaptions: openCaptions)
        } else if let selection, model.recordIDs.contains(selection) {
            TranscriptView(id: selection, bottom: pageBottom, start: start, openSession: showSession,
                           close: { self.selection = nil }, namespace: namespace,
                           showInfo: { sheet = .info(selection) }, covered: sheet != nil,
                           reveal: reveal?.record == selection ? reveal : nil, revealed: { reveal = nil },
                           dialogUp: $pageDialog, deleteRequests: deleteRequests)
                .id(selection)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: Size.emptyGlyph))
                .foregroundStyle(.quaternary)
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaBar(edge: .bottom) {
                    if pageBottom == .record { SmallRecord(model: model, start: start) }
                    else if pageBottom == .sessionBar { SessionBar(model: model, open: showSession, namespace: namespace) }
                }
        }
    }

    /// The session screen as a full-screen page, on a narrow screen while it is in front.
    private var coverShown: Binding<Bool> {
        Binding { running && (captions || (!regular && sessionInFront)) } set: { shown in
            // Put away by the system: the session goes to its bar, captions and all.
            guard !shown else { return }
            captions = false
            if !regular { sessionInFront = false }
        }
    }

    private func openCaptions() { captions = true }

    /// Back to the session screen: in the same cover on a narrow screen, in the detail on a wide one.
    private func closeCaptions() { captions = false }

    /// The library's bottom: the dock, or the session's bar once its screen has been put away. On a narrow screen
    /// the dock stays under the session page, so the page closes back onto it.
    private var libraryBottom: LibraryBottom {
        guard running else { return .dock }
        if !sessionInFront { return .sessionBar }
        return regular ? .none : .dock
    }

    /// A page the library isn't beside carries Record, or the bar of a session that runs out of sight.
    private var pageBottom: PageBottom {
        let libraryBeside = regular && columns != .detailOnly
        guard !libraryBeside else { return .none }
        if running { return sessionInFront ? .none : .sessionBar }
        return .record
    }

    @ViewBuilder private func sheetContent(_ sheet: AppSheet) -> some View {
        switch sheet {
        case .vocabulary:
            // A sheet says what goes wrong over itself: the window behind it can't show an alert while it is up.
            VocabularySheet().modifier(AlertPresenter(model: model))
        case .settings: SettingsView()
        case .recentlyDeleted: RecentlyDeletedView().modifier(AlertPresenter(model: model))
        case .info(let id): TranscriptInfo(id: id, compact: !regular).modifier(AlertPresenter(model: model))
        case .apiKey:
            // One service's key at a time: what follows asks for the next one if it still needs it.
            let service = model.keyToAsk(for: afterKey)
            APIKeySheet(service: service, choices: model.offersTextChoice(for: afterKey) ? KeyService.allCases : []) {
                self.sheet = nil
                switch afterKey {
                case .start: start()
                case .summarize(let id): Task { await model.summarize(id) }
                case .translate(let id): Task { await model.completeTranslation(id) }
                case .translateInto(let id, let target): model.translate(id, into: target)
                case .pickFiles: Task { try? await Task.sleep(for: .milliseconds(500)); pickFiles() }
                case .pickPhotos: Task { try? await Task.sleep(for: .milliseconds(500)); pickPhotos() }
                case .importFiles(let urls): model.offerFiles(urls)
                case .chooseEngine(let provider): model.chooseEngine(provider)
                case .none, .addKey: break
                }
            }
            .id(service)
        }
    }

    /// The window's commands, for the menu bar and the keyboard.
    /// Each only while it can be done: nothing — a sheet, a picker, an alert — is in front of the window; the library's
    /// own commands not while the session's page or its captions cover it.
    private var windowActions: WindowActions {
        let blocked = sheet != nil || importing || pickingPhotos || model.alert != nil || libraryDialog || pageDialog
        let covered = captions || (!regular && sessionInFront && running)
        func when(_ allowed: Bool, _ action: @escaping WindowActions.Action) -> WindowActions.Action? { allowed ? action : nil }
        let record: WindowActions.Action?
        switch model.phase {
        case .idle: record = when(!blocked && !covered, { start() })
        case .preparing: record = when(!blocked, { model.cancelStart() })
        case .recording, .paused: record = when(!blocked, { model.stop() })
        case .finishing: record = nil
        }
        return WindowActions(recording: running, record: record,
                             importFiles: when(!blocked && !covered, { pickFiles() }),
                             find: when(!blocked && !covered, { findInLibrary() }),
                             settings: when(!blocked && !covered, { showSettings() }),
                             captions: when(running && !blocked && !captions, { openCaptions() }),
                             info: when(selection != nil && !blocked && !covered, { showInfo() }),
                             // Not while the search field has the keyboard, where ⌘⌫ deletes words.
                             delete: when(selection != nil && selection != model.activeRecordID && !blocked && !covered
                                          && !searchShown, { deleteRequests += 1 }))
    }

    private var canImport: Bool { windowActions.importFiles != nil }

    /// The menu bar's Import, and ⌘O, while the window can import.
    private func offerImport(_ can: Bool) {
        if can {
            MenuBuilder.importFiles = { pickFiles() }
        } else {
            MenuBuilder.importFiles = nil
        }
    }

    /// The library comes first — in a wide window beside the page, in a narrow one instead of it — and its search once
    /// it is in front: asked again, the field takes the keyboard again.
    private func findInLibrary() {
        if regular {
            if columns == .detailOnly { withAnimation { columns = .doubleColumn } }
        } else {
            selection = nil
        }
        // Once the library is in front, its field takes the keyboard; words already typed stay.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            findRequests += 1
        }
    }

    private func showSettings() { sheet = .settings }

    private func showInfo() {
        if let selection { sheet = .info(selection) }
    }

    // MARK: Moving between them

    /// Starts a session, or asks for the key the chosen engine needs first.
    private func start() {
        if model.needsKey {
            afterKey = .start
            sheet = .apiKey
        } else {
            model.start()
        }
    }

    /// Shows the key sheet someone asked for — also one asked for before this screen was there.
    private func askForKey() {
        guard let request = model.takeKeyRequest() else { return }
        afterKey = request
        sheet = .apiKey
    }

    private func showVocabulary() { sheet = .vocabulary }

    /// Opens the file picker, or the key sheet first when the files would need it.
    private func pickFiles() {
        if model.needsFileKey {
            afterKey = .pickFiles
            sheet = .apiKey
        } else {
            importing = true
        }
    }

    /// Opens the photo library's videos, or the key sheet first.
    private func pickPhotos() {
        if model.needsFileKey {
            afterKey = .pickPhotos
            sheet = .apiKey
        } else {
            pickingPhotos = true
        }
    }

    private func showSession() {
        guard running else { return }
        if regular { selection = nil }
        sessionInFront = true
    }

    private func phaseChanged(from old: AppModel.Phase, to new: AppModel.Phase) {
        announce(from: old, to: new)
        if new != .idle, sheet == .vocabulary { sheet = nil }
        if new == .idle { captions = false }
        if old == .preparing && new == .recording {
            // Recording takes the screen, over any sheet; on a wide one the sidebar steps aside.
            sheet = nil
            if regular {
                columnsBeforeSession = columns
                selectionBeforeSession = selection
                selection = nil
                withAnimation { columns = .detailOnly }
            }
            sessionInFront = true
        }
        guard new == .idle else { return }
        // A session stopped from its own screen lands on its transcript; one stopped from the bar, discarded, or that
        // never began just ends.
        if sessionInFront, let saved = model.lastSavedID, saved != landed {
            landing = saved
            landed = saved
        }
        endSession()
        // On a wide screen the transcript opens in the detail at once; on a narrow one once the session page is gone.
        if regular {
            if landing == nil, selection == nil { selection = selectionBeforeSession }
            land()
        }
        selectionBeforeSession = nil
    }

    /// What VoiceOver says as a session changes, however it was asked for — a key, the Action button, the Lock Screen.
    private func announce(from old: AppModel.Phase, to new: AppModel.Phase) {
        let words: String
        switch new {
        case .recording where old == .preparing || old == .paused: words = T("Recording Now")
        case .paused: words = L("Paused")
        case .finishing: words = T("Finishing…")
        case .idle where old == .finishing || old == .recording || old == .paused:
            guard let id = model.lastSavedID, let record = model.records.first(where: { $0.id == id }) else { return }
            words = record.error.map { T($0) } ?? record.shownTitle + ", " + L("Saved")
        default: return
        }
        AccessibilityNotification.Announcement(words).post()
    }

    /// Opens the transcript the session saved.
    private func land() {
        guard let landing else { return }
        self.landing = nil
        selection = landing
    }

    private func endSession() {
        sessionInFront = false
        if let before = columnsBeforeSession {
            withAnimation { columns = before }
            columnsBeforeSession = nil
        }
    }

    /// A session felt as it starts, pauses and resumes.
    private func phaseFeedback(_ old: AppModel.Phase, _ new: AppModel.Phase) -> SensoryFeedback? {
        switch (old, new) {
        case (.preparing, .recording), (.recording, .finishing), (.paused, .finishing): .impact(weight: .medium)
        case (.recording, .paused), (.paused, .recording): .impact(weight: .light)
        default: nil
        }
    }

    /// The transcript open when the app was last left; on a wide screen, the newest one when none was.
    private func restore() {
        guard !restored else { return }
        restored = true
        #if DEBUG
        DebugMetrics.note("first screen")
        #endif
        columns = libraryHidden ? .detailOnly : .doubleColumn
        if let id = UUID(uuidString: storedSelection), model.recordIDs.contains(id) {
            selection = id
        } else if regular {
            selection = model.records.max { $0.createdAt < $1.createdAt }?.id
        }
        #if DEBUG
        // Screenshots of a file on its way open the one being transcribed; others open the newest transcript, and its
        // Info.
        if UserDefaults.standard.bool(forKey: "AltranscribeDemoOpenFile"), let first = model.fileOrder.first { selection = first }
        if UserDefaults.standard.bool(forKey: "AltranscribeDemoOpenNewest") {
            selection = model.records.max { $0.createdAt < $1.createdAt }?.id
        }
        if UserDefaults.standard.bool(forKey: "AltranscribeDemoInfo"), let selection {
            Task {
                try? await Task.sleep(for: .seconds(1))
                sheet = .info(selection)
            }
        }
        // Screenshots: Settings open, or a session's captions once it has a few lines.
        if UserDefaults.standard.bool(forKey: "AltranscribeDemoSettings") {
            Task {
                try? await Task.sleep(for: .seconds(1))
                sheet = .settings
            }
        }
        if UserDefaults.standard.bool(forKey: "AltranscribeDemoCaptions") {
            Task {
                try? await Task.sleep(for: .seconds(9))
                if running { captions = true }
            }
        }
        #endif
    }
}

/// The one alert the app shows: a problem to acknowledge, or the way to the microphone setting. A sheet carries its own,
/// so a problem met in Settings shows over Settings.
struct AlertPresenter: ViewModifier {
    @Bindable var model: AppModel
    var active = true

    func body(content: Content) -> some View {
        content.alert(model.alert?.title ?? "", isPresented: shown) {
            if model.alert?.opensSettings == true {
                Button(T("Open Settings")) {
                    model.alert = nil
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button(L("Cancel"), role: .cancel) { model.alert = nil }
            } else {
                Button(L("OK"), role: .cancel) { model.alert = nil }
            }
        }
    }

    private var shown: Binding<Bool> {
        Binding { active && model.alert != nil } set: { if !$0, active { model.alert = nil } }
    }
}
