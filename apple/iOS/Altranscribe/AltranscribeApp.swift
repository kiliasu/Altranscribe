import AppIntents
import SwiftUI
import AltranscribeCore

@main
struct AltranscribeApp: App {
    @State private var model: AppModel

    init() {
        let model = AppModel()
        _model = State(initialValue: model)
        // The Live Activity's buttons and the App Shortcut act on this model, also when they launch the app unseen.
        AppDependencyManager.shared.add(dependency: SessionControls(model: model))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
        .commands { AppCommands() }
    }
}

/// What a window offers the menu bar and the keyboard.
struct WindowActions {
    typealias Action = @MainActor () -> Void
    let recording: Bool
    /// Each is nil while it can't be done: something is in front of the window, or the session is between states.
    let record: Action?
    let importFiles: Action?
    let find: Action?
    let settings: Action?
    /// While a session runs.
    let captions: Action?
    /// With a transcript open.
    let info: Action?
    let delete: Action?
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
}

/// The menu bar on iPad, and the keyboard's shortcuts everywhere: record or stop, import, search, captions, Info.
struct AppCommands: Commands {
    @FocusedValue(\.windowActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(T("Settings") + "…") { actions?.settings?() }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(actions?.settings == nil)
        }
        CommandGroup(replacing: .newItem) {
            // Named as Record is: what it starts is a transcription.
            Button(actions?.recording == true ? T("Stop Transcription") : L("Start Transcription")) { actions?.record?() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(actions?.record == nil)
            Button(L("Import") + "…") { actions?.importFiles?() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions?.importFiles == nil)
            Button(L("Info")) { actions?.info?() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(actions?.info == nil)
        }
        CommandGroup(after: .textEditing) {
            Button(L("Search")) { actions?.find?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(actions?.find == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button(L("Delete Transcript…")) { actions?.delete?() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(actions?.delete == nil)
        }
        CommandGroup(before: .toolbar) {
            Button(T("Captions")) { actions?.captions?() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(actions?.captions == nil)
        }
    }
}
