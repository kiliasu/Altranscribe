import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

@MainActor final class SettingsNavigationTests: XCTestCase {
    override func setUp() async throws {
        // Settings pages read API keys; keep them away from the person's real Keychain items.
        KeychainStore.service = "app.altranscribe.mac.api.tests"
    }

    /// Settings opens on the tab and the engine the main window asks for, and moves between its tabs, with each
    /// engine's group, without SwiftUI having to give a control a size it cannot have.
    func testSettingsOpensWhereTheMainWindowAsksAndSettlesOnEachTab() throws {
        let start = Date()
        let model = AppModel(paths: AppPaths(root: temporaryRoot()))
        model.settingsPage = .speech
        model.settingsFocus = .whisper
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        window.orderFront(nil)
        defer { window.close() }
        settle(0.5)
        XCTAssertNil(model.settingsFocus, "The Speech tab takes the engine it was asked to open")
        for engine in SpeechProvider.allCases {
            model.settingsFocus = engine
            settle(0.3)
            XCTAssertNil(model.settingsFocus, "\(engine)")
        }
        for page in [SettingsPage.text, .general, .speech, .text, .general] {
            model.settingsPage = page
            settle(0.4)
        }
        for service in TextService.allCases {
            model.settings.switchTextService(to: service)
            settle(0.3)
        }
        let faults = try invalidSizeReports(since: start)
        XCTAssertTrue(faults.isEmpty, "SwiftUI reported \(faults.count) invalid control sizes, such as: \(faults.prefix(2))")
    }
}
