import AppIntents
import SwiftUI
import AltranscribeCore

@main
struct AltranscribeApp: App {
    @UIApplicationDelegateAdaptor(MenuBuilder.self) private var menuBuilder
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

/// The menu bar's parts that come from the system and have nothing to act on here. Its Open takes ⌘O before the app's
/// own commands go in — and a command whose keys are taken is left out, with the rest of its group — so it becomes
/// Import, run by the window; its text Find, which would take ⌘F from the library's search, goes.
final class MenuBuilder: UIResponder, UIApplicationDelegate {
    private static let open = NSSelectorFromString("open:")
    /// The window's Import, while it can be done.
    static var importFiles: WindowActions.Action? {
        didSet { canImport = importFiles != nil }
    }
    /// Read where the menu asks who can import: the command is greyed out when no one can.
    nonisolated(unsafe) private static var canImport = false

    override func responds(to aSelector: Selector!) -> Bool {
        aSelector == Self.open ? Self.canImport : super.responds(to: aSelector)
    }

    @objc func open(_ sender: Any?) { Self.importFiles?() }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        builder.replace(command: Self.open, with: [
            UIKeyCommand(title: L("Import") + "…", action: Self.open, input: "o", modifierFlags: .command)
        ])
        builder.remove(menu: .find)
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
        }
        // Import, on ⌘O, is the system's Open: MenuBuilder.
        CommandGroup(after: .importExport) {
            Button(L("Get Info")) { actions?.info?() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(actions?.info == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button(L("Delete Transcript…")) { actions?.delete?() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(actions?.delete == nil)
            // Where the system's Find was, which MenuBuilder takes away: the library's search. (A text-editing group
            // has no menu on iPad.)
            Divider()
            Button(L("Search")) { actions?.find?() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(actions?.find == nil)
        }
        CommandGroup(before: .toolbar) {
            Button(T("Captions")) { actions?.captions?() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(actions?.captions == nil)
        }
    }
}
