import SwiftUI
import AltranscribeCore

/// What the app shows as a sheet; one at a time.
enum AppSheet: String, Identifiable {
    case options, settings, apiKey
    var id: String { rawValue }
}

/// The library and the transcript it leads to: a stack on a narrow screen, two columns on a wide one.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @SceneStorage("selection") private var storedSelection = ""
    @SceneStorage("libraryHidden") private var libraryHidden = false
    @State private var selection: UUID?
    @State private var columns = NavigationSplitViewVisibility.doubleColumn
    @State private var sheet: AppSheet?
    @State private var restored = false

    var body: some View {
        splitView
            .sheet(item: $sheet, content: sheetContent)
            .modifier(AlertPresenter(model: model, active: sheet == nil))
            .onChange(of: selection) { _, id in storedSelection = id?.uuidString ?? "" }
            .onChange(of: columns) { _, columns in libraryHidden = columns == .detailOnly }
            .onChange(of: model.activeRecordID) { _, id in activeChanged(id) }
            .onChange(of: model.phase) { _, phase in if phase != .idle, sheet == .options { sheet = nil } }
            .onChange(of: model.recordIDs) { _, ids in if let selection, !ids.contains(selection) { self.selection = nil } }
            .onAppear(perform: restore)
            .task {
                await model.refreshKeys()
                await model.refreshAppleSpeech()
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "AltranscribeDemoAutostart") { start() }
                #endif
            }
            .sensoryFeedback(trigger: model.phase, phaseFeedback)
            .sensoryFeedback(.success, trigger: model.savedSessions)
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columns) {
            LibraryView(regular: sizeClass == .regular, selection: $selection, sheet: $sheet, start: start, openActive: openActive)
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 400)
        } detail: {
            NavigationStack { detail }
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder private var detail: some View {
        if let selection, model.recordIDs.contains(selection) {
            TranscriptView(id: selection, libraryVisible: libraryVisible, start: start, openActive: openActive,
                           close: { self.selection = nil })
                .id(selection)
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 56))
                .foregroundStyle(.quaternary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: AppSheet) -> some View {
        switch sheet {
        case .options: SessionOptionsView(regular: sizeClass == .regular)
        case .settings: SettingsView()
        case .apiKey:
            APIKeySheet {
                self.sheet = nil
                model.start()
            }
        }
    }

    /// A session felt as it starts, pauses and resumes.
    private func phaseFeedback(_ old: AppModel.Phase, _ new: AppModel.Phase) -> SensoryFeedback? {
        switch (old, new) {
        case (.preparing, .recording): .impact(weight: .medium)
        case (.recording, .paused), (.paused, .recording): .impact(weight: .light)
        default: nil
        }
    }

    /// Whether the library is on screen beside the transcript.
    private var libraryVisible: Bool { sizeClass == .regular && columns != .detailOnly }

    /// Starts a session, or asks for the key the chosen engine needs first.
    private func start() {
        if model.needsKey { sheet = .apiKey } else { model.start() }
    }

    private func openActive() {
        if let id = model.activeRecordID { selection = id }
    }

    /// A session that starts opens its transcript.
    private func activeChanged(_ id: UUID?) {
        if let id { selection = id }
    }

    /// The transcript open when the app was last left; on a wide screen, the newest one when none was.
    private func restore() {
        guard !restored else { return }
        restored = true
        // The library stays beside the transcript in either orientation, unless it was hidden.
        columns = libraryHidden ? .detailOnly : .doubleColumn
        if let id = UUID(uuidString: storedSelection), model.recordIDs.contains(id) {
            selection = id
        } else if sizeClass == .regular {
            selection = model.records.first?.id
        }
    }
}

/// The one alert the app shows: a problem to acknowledge, or the way to the microphone setting. A sheet carries its own,
/// so a problem met in Settings shows over Settings.
struct AlertPresenter: ViewModifier {
    @Bindable var model: AppModel
    var active = true

    func body(content: Content) -> some View {
        content.alert(model.alert?.title ?? "", isPresented: shown) {
            if model.alert == .microphone {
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
