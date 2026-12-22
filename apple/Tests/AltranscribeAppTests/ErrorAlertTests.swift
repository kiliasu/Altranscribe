import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

@MainActor final class ErrorAlertTests: XCTestCase {
    private func model() -> AppModel {
        AppModel(paths: AppPaths(root: temporaryRoot()), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
    }

    /// Drive the environment changes caused by a sheet taking focus, even under
    /// a test runner that never becomes the frontmost application.
    func testSheetSurvivesItsParentLosingFocusAndIsNotShownInBothWindows() throws {
        let app = model()
        app.settings.textProvider = .compatible
        app.settings.textModel = ""
        var record = TranscriptRecord(title: "Meeting", source: .file, language: "en", speechModel: "test")
        record.status = .completed
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello.")]
        app.records = [record]
        app.destination = .transcript(record.id)

        func content(active: Bool) -> some View {
            Text("Window").frame(width: 560, height: 320)
                .modifier(ErrorAlert(model: app))
                .environment(\.appearsActive, active)
        }
        let main = NSHostingController(rootView: content(active: false))
        let settings = NSHostingController(rootView: content(active: false))
        let first = NSWindow(contentViewController: main)
        let second = NSWindow(contentViewController: settings)
        first.orderFront(nil)
        second.orderFront(nil)
        defer {
            app.error = nil
            settle()
            first.close()
            second.close()
        }
        settle()
        let target = app.settings.targetLanguage
        app.postProcess(record, summary: false, into: "ja")
        XCTAssertEqual(app.settings.targetLanguage, target)
        XCTAssertFalse(app.busy)
        settle()
        let expected = LocalizedText("Translation or summary needs a text model.")
        XCTAssertEqual(app.error, expected)
        XCTAssertNil(first.attachedSheet)
        XCTAssertNil(second.attachedSheet)

        main.rootView = content(active: true)
        settle(0.35)
        let sheet = try XCTUnwrap(first.attachedSheet)
        let shown = try XCTUnwrap(app.presentedError)
        XCTAssertEqual(shown.message, expected)
        main.rootView = content(active: false)
        settings.rootView = content(active: true)
        settle(0.4)
        XCTAssertTrue(first.attachedSheet === sheet)
        XCTAssertTrue(sheet.isVisible)
        XCTAssertNil(second.attachedSheet)
        XCTAssertEqual(app.presentedError?.id, shown.id)
        XCTAssertEqual(app.error, expected)

        app.dismissError(shown.id)
        settle(0.35)
        XCTAssertNil(first.attachedSheet)
        XCTAssertNil(app.error)
        XCTAssertNil(app.presentedError)
        app.settings.textModel = "test-model"
        var empty = record
        empty.segments = []
        app.records = [empty]
        // A menu opened earlier can still hold the transcript with its old text. The library's version counts.
        for shown in [empty, record] {
            app.postProcess(shown, summary: true)
            XCTAssertFalse(app.busy, "A transcript without text has nothing to send")
            XCTAssertNil(app.error)
        }
        app.error = LocalizedText("Save an API key for the text service.")
        settle(0.35)
        XCTAssertNotNil(second.attachedSheet)
        XCTAssertNil(first.attachedSheet)
    }

    func testClosingThePresentingWindowReleasesItsErrorAndIgnoresALateDismissal() throws {
        let app = model()
        let main = UUID(), settings = UUID()
        app.error = CapturePermission.systemAudio.message
        app.presentError(in: main)
        let first = try XCTUnwrap(app.presentedError)
        app.releaseError(from: settings)
        app.presentError(in: settings)
        XCTAssertEqual(app.presentedError?.id, first.id)

        app.releaseError(from: main)
        XCTAssertTrue(app.canPresentError)
        app.presentError(in: settings)
        let next = try XCTUnwrap(app.presentedError)
        XCTAssertEqual(next.window, settings)
        XCTAssertNotEqual(first.id, next.id)
        app.dismissError(first.id)
        XCTAssertEqual(app.presentedError?.id, next.id)
        XCTAssertEqual(CapturePermission.named(by: app.error), .systemAudio)
        // A second error arrives while the first one is still presented.
        let newer = LocalizedText(verbatim: "second")
        app.error = newer
        XCTAssertEqual(app.presentedError?.message, next.message)
        app.dismissError(next.id)
        XCTAssertTrue(app.canPresentError)
        app.presentError(in: settings)
        XCTAssertEqual(app.presentedError?.message, newer)
        app.error = nil
        XCTAssertNil(app.presentedError)
        XCTAssertFalse(app.canPresentError)
    }

    func testErrorWaitsForOtherSheetsAndBlocksStartUntilAnswered() throws {
        let app = model()
        app.settings.speechProvider = .compatible
        app.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        XCTAssertEqual(app.startAction, .live)
        let window = UUID()
        app.chooseBatchExport()
        XCTAssertNil(app.startAction)
        app.error = LocalizedText(verbatim: "failure")
        app.presentError(in: window)
        XCTAssertNil(app.presentedError)
        app.batchExport = nil
        app.pendingDeletion = UUID()
        app.presentError(in: window)
        XCTAssertNil(app.presentedError)
        app.pendingDeletion = nil
        XCTAssertNil(app.startAction)
        app.presentError(in: window)
        let shown = try XCTUnwrap(app.presentedError)
        XCTAssertNil(app.startAction)
        app.dismissError(shown.id)
        XCTAssertEqual(app.startAction, .live)
    }
}
