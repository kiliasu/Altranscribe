import SwiftUI
import AltranscribeCore

@main
struct AltranscribeApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}
