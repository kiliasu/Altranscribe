import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

/// Keep a request in flight until the test cancels it. No network traffic.
private final class PendingTextRequest: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor final class TranscriptInteractionTests: XCTestCase {
    override func setUp() async throws {
        KeychainStore.service = "app.altranscribe.mac.api.tests"
    }

    private func transcript(_ title: String) -> TranscriptRecord {
        var record = TranscriptRecord(title: title, source: .file, language: "en", speechModel: "fixture")
        record.status = .completed
        record.segments = (0..<160).map { index in
            TranscriptSegment(start: Double(index), end: Double(index + 1), text: "Line \(index)")
        }
        record.segments[74].text = "The first skylark"
        return record
    }

    /// These fixtures have two sidebar rows and a transcript hundreds of lines long.
    private func transcriptScroll(in window: NSWindow) throws -> NSScrollView {
        let scrolls = views(in: window).compactMap { $0 as? NSScrollView }
        let scroll = try XCTUnwrap(scrolls.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        XCTAssertGreaterThan(scroll.documentView?.frame.height ?? 0, 2_000)
        return scroll
    }

    func testColdFileOpenSelectsTheSameSidebarRowAsOpeningWhileRunning() throws {
        let model = AppModel(paths: AppPaths(root: temporaryRoot()),
                             serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        // A scrolling history makes the two fixed page rows part of a lazy list.
        model.records = (0..<28).map { transcript("Previous meeting \($0)") }
        let delegate = AppDelegate()
        let files = ["a.wav", "b.wav", "c.mov"].map { model.paths.root.appendingPathComponent($0) }
        delegate.application(NSApplication.shared, open: [files[0], files[0]])
        var reopens = 0
        let view = ContentView(model: model).onAppear {
            delegate.connect(model) { reopens += 1 }
            delegate.application(NSApplication.shared, open: [files[1], files[0]])
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask.insert(.fullSizeContentView)
        window.setContentSize(NSSize(width: 1240, height: 800))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        // Compare the two page rows in the same window. No font, theme or display-scale assumptions.
        func rows() throws -> Data {
            let scroll = try XCTUnwrap(views(in: window).compactMap { $0 as? NSScrollView }
                .first { $0.bounds.width >= 190 && $0.bounds.width <= 275 })
            let list = try XCTUnwrap(scroll.documentView)
            let region = list.visibleRect
            let image = try XCTUnwrap(list.bitmapImageRepForCachingDisplay(in: region))
            list.cacheDisplay(in: region, to: image)
            // Toolbar changes can resize the empty area below the rows.
            let top = min(image.pixelsHigh, Int(168 * window.backingScaleFactor))
            return Data(bytes: try XCTUnwrap(image.bitmapData), count: image.bytesPerRow * top)
        }
        settle(0.8)
        XCTAssertEqual(model.destination, .files)
        XCTAssertEqual(model.queue.map(\.url), Array(files.prefix(2)))
        XCTAssertEqual(reopens, 0)
        let cold = try rows()
        model.destination = .live
        settle(0.6)
        let live = try rows()
        // Keep the queue badge identical while comparing the actual selected row.
        delegate.application(NSApplication.shared, open: [files[1], files[0]])
        settle(0.6)
        XCTAssertEqual(reopens, 1)
        XCTAssertEqual(model.queue.map(\.url), Array(files.prefix(2)))
        XCTAssertEqual(model.destination, .files)
        let warm = try rows()
        XCTAssertNotEqual(live, warm)
        XCTAssertEqual(cold, warm)
        delegate.application(NSApplication.shared, open: [files[1], files[2]])
        XCTAssertEqual(reopens, 2)
        XCTAssertEqual(model.queue.map(\.url), files)
    }

    func testRenamingAnotherSearchResultOpensAtItsEditor() throws {
        let model = AppModel(paths: AppPaths(root: temporaryRoot()))
        let first = transcript("First"), other = transcript("Other")
        model.records = [first, other]
        model.search = "skylark"
        model.destination = .transcript(first.id)
        let window = mainWindow(model, size: NSSize(width: 900, height: 645))
        settle(0.5)
        XCTAssertGreaterThan(try transcriptScroll(in: window).contentView.bounds.minY, 1_000)

        // RecordActions opens the other page and requests Rename in the same update.
        model.destination = .transcript(other.id)
        model.renamingRecordID = other.id
        settle(0.6)
        let scroll = try transcriptScroll(in: window)
        XCTAssertEqual(scroll.contentView.bounds.minY + scroll.contentInsets.top, 0, accuracy: 1)
        XCTAssertEqual(model.renamingRecordID, other.id)
        if window.isKeyWindow {
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, other.title)
        }
        model.renamingRecordID = nil
        settle(0.3)
        XCTAssertEqual(scroll.contentView.bounds.minY + scroll.contentInsets.top, 0, accuracy: 1)
    }

    func testPostProcessingReservesSpaceAboveAnyOpenTranscriptUntilCancelled() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingTextRequest.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = AppModel(paths: AppPaths(root: temporaryRoot()), api: APIClient(session: session),
                             serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        model.settings.textModel = "test-model"
        let first = transcript("First"), other = transcript("Other")
        model.records = [first, other]
        model.search = "skylark"
        model.destination = .transcript(first.id)
        let window = mainWindow(model, size: NSSize(width: 860, height: 560))
        settle(0.5)

        // The bar reduces the usable viewport. A row in the scrollable header cannot do that.
        func readingTop() throws -> CGFloat {
            let scroll = try transcriptScroll(in: window)
            XCTAssertGreaterThan(scroll.contentView.bounds.minY, 1_000, "Keep the reader near the match")
            return scroll.contentView.convert(scroll.contentView.bounds, to: nil).maxY - scroll.contentInsets.top
        }
        let top = try readingTop()
        model.postProcess(first, summary: true)
        settle(0.4)
        XCTAssertEqual(model.postProcessingID, first.id)
        XCTAssertLessThan(try readingTop(), top - 20)
        model.destination = .transcript(other.id)
        settle(0.5)
        XCTAssertLessThan(try readingTop(), top - 20)
        model.cancel()
        settle(0.4)
        XCTAssertNil(model.postProcessingID)
        XCTAssertNil(model.error)
        XCTAssertEqual(try readingTop(), top, accuracy: 1)
    }

    func testRecoveredDraftIsLabeledOnlyUntilARegularTranslationExists() {
        var line = TranscriptSegment(start: 0, end: 1, text: "Good morning")
        func row() -> SegmentRow { SegmentRow(segment: line, textSize: 15) }
        let original = row()
        XCTAssertNil(line.displayedTranslation)
        line.recoveredTranslation = "清晨"
        XCTAssertNotEqual(row(), original, "An equatable row must refresh when a draft arrives")
        XCTAssertEqual(line.displayedTranslation?.text, "清晨")
        XCTAssertEqual(line.displayedTranslation?.recovered, true)
        line.translation = ""
        XCTAssertEqual(line.displayedTranslation?.recovered, true)
        var record = transcript("First")
        record.segments[74] = line
        XCTAssertTrue(record.matches("清晨"))
        XCTAssertEqual(SearchHighlight.firstLine(with: "清晨", in: record), line.id)
        line.translation = "早上好"
        XCTAssertEqual(line.displayedTranslation?.text, "早上好")
        XCTAssertEqual(line.displayedTranslation?.recovered, false)
        record.segments[74] = line
        XCTAssertFalse(record.matches("清晨"))
        XCTAssertNil(SearchHighlight.firstLine(with: "清晨", in: record))
        XCTAssertEqual(SearchHighlight.firstLine(with: "早上好", in: record), line.id)
    }
}
