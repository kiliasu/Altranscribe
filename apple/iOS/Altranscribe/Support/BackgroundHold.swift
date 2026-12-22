import UIKit

/// A little time to finish after the app leaves the screen: a session stopped from the Lock Screen, or a summary being
/// written, completes instead of waiting for the next launch.
@MainActor final class BackgroundHold {
    private var task: UIBackgroundTaskIdentifier = .invalid

    init(_ name: String) {
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
