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
        func checkLayout(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, 560, accuracy: 1, file: file, line: line)
            for view in views(in: window) where !view.isHiddenOrHasHiddenAncestor {
                let size = view.frame.size
                XCTAssertTrue(size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0,
                              "Invalid frame in \(type(of: view)) on \(model.settingsPage)", file: file, line: line)
            }
        }
        settle(0.4)
        checkLayout()
        XCTAssertNil(model.settingsFocus, "The Speech tab takes the engine it was asked to open")
        model.settingsFocus = .gemini
        settle(0.25)
        checkLayout()
        XCTAssertNil(model.settingsFocus, "Asked again while it is open")
        for page in [SettingsPage.text, .general, .speech] {
            model.settingsPage = page
            settle(0.3)
            checkLayout()
        }
        model.settingsPage = .text
        for service in TextService.allCases {
            model.settings.switchTextService(to: service)
            settle(0.2)
            checkLayout()
        }
        let faults = try invalidSizeReports(since: start)
        XCTAssertTrue(faults.isEmpty, "SwiftUI reported \(faults.count) invalid control sizes, such as: \(faults.prefix(2))")
    }
}
