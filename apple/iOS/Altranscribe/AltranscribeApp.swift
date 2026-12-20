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
    }
}
