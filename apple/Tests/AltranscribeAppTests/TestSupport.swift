import XCTest
import OSLog
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

/// What the app's tests share: a data folder of their own, a run loop that turns, the views of a window, and
/// SwiftUI's reports of controls it had to size wrongly.
extension XCTestCase {
    /// A fresh folder for the app's data, removed when the test ends.
    func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Lets the main run loop turn, so SwiftUI can update the views and lay them out.
    func settle(_ seconds: Double = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Every view of a window, the frame view's included.
    @MainActor func views(in window: NSWindow) -> [NSView] {
        func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }
        return (window.contentView?.superview ?? window.contentView).map { descendants(of: $0) } ?? []
    }

    /// SwiftUI's reports, in this process's log, of AppKit controls given a size outside their own limits.
    func invalidSizeReports(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let filter = NSPredicate(format: "subsystem == %@ AND category == %@", "com.apple.SwiftUI", "Invalid Configuration")
        return try store.getEntries(at: store.position(date: start), matching: filter)
            .compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
            .filter { $0.contains("doesn't satisfy") }
    }

    /// Runs `body` with the inspector shown, as it is by default, and puts the saved preference back afterwards.
    func withInspectorShown(_ body: () throws -> Void) rethrows {
        let previous = UserDefaults.standard.object(forKey: "showInspector")
        UserDefaults.standard.set(true, forKey: "showInspector")
        defer { UserDefaults.standard.set(previous, forKey: "showInspector") }
        try body()
    }

    /// The main window's content in a window of the given size, closed when the test ends.
    @MainActor func mainWindow(_ model: AppModel, size: NSSize) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        window.styleMask.insert(.fullSizeContentView) // As in the app's SwiftUI window.
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        return window
    }
}
