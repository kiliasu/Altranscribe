import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

@MainActor final class TransportLayoutTests: XCTestCase {
    func testRecordingControlsFitTheMinimumDetailColumn() throws {
        let model = AppModel(paths: AppPaths(root: temporaryRoot()), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        model.settings.translate = true
        model.phase = .recording
        let view = NSHostingController(rootView: TransportBar(model: model).docked())
        // The 860-point window beside the 270-point sidebar: one line, as in a wide window.
        let page = view.sizeThatFits(in: CGSize(width: 590, height: 200))
        let wide = view.sizeThatFits(in: CGSize(width: 1_000, height: 200))
        XCTAssertLessThanOrEqual(page.width, 590)
        XCTAssertEqual(page.height, wide.height, "Recording controls stand on one line on the narrowest page")
        let narrow = view.sizeThatFits(in: CGSize(width: 320, height: 200))
        XCTAssertGreaterThan(narrow.height, wide.height, "Narrower still, the state and the controls stand one above the other")
        XCTAssertLessThanOrEqual(narrow.width, 320, "The transport must not force the split view wider during live translation")
    }
}
