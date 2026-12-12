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
        let files = ["a.wav", "b.wav"].map { model.paths.root.appendingPathComponent($0) }
        delegate.application(NSApplication.shared, open: files)
        let view = ContentView(model: model).onAppear { delegate.connect(model) {} }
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
        let cold = try rows()
        model.destination = .live
        settle(0.6)
        let live = try rows()
        delegate.application(NSApplication.shared, open: files)
        settle(0.6)
        let warm = try rows()
        XCTAssertNotEqual(live, warm)
        XCTAssertEqual(cold, warm)
    }

    func testNavigationConsumesSearchWhileRenamingOrFollowing() {
        let record = transcript("First")
        func request(_ words: String = "skylark", editing: Bool = false, growing: Bool = false) -> TranscriptNavigation {
            TranscriptNavigation(recordID: record.id, highlight: words, editingTitle: editing, growing: growing)
        }
        let search = request(), rename = request(editing: true), live = request(growing: true)
        XCTAssertEqual(search.target(after: nil, in: record), .line(record.segments[74].id))
        XCTAssertEqual(rename.target(after: nil, in: record), .title)
        XCTAssertEqual(rename.target(after: search, in: record), .title)
        XCTAssertNil(search.target(after: rename, in: record))
        XCTAssertNil(live.target(after: nil, in: record))
        XCTAssertNil(search.target(after: live, in: record))
        XCTAssertNil(request("").target(after: search, in: record))
        XCTAssertEqual(request("Line 52").target(after: rename, in: record), .line(record.segments[52].id))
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
        let model = AppModel(paths: AppPaths(root: temporaryRoot()), api: APIClient(session: session))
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
        for summary in [true, false] {
            model.postProcess(first, summary: summary)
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
            model.destination = .transcript(first.id)
            settle(0.5)
        }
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
