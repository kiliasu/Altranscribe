import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

/// Check the window's real controls across page changes. A feedback loop can crash AppKit;
/// SwiftUI's invalid-size reports also catch the bad proposal before the loop starts.
@MainActor final class LayoutStabilityTests: XCTestCase {
    func testMinimumWindowSettlesWhenMovingFromAnImportToLiveCapture() throws {
        let start = Date(), root = temporaryRoot()
        let model = AppModel(paths: AppPaths(root: root), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        model.settings.speechProvider = .whisper
        model.settings.modelPath = ""
        let minimum = NSSize(width: 860, height: 560)
        let window = mainWindow(model, size: minimum)
        settle(0.4)
        XCTAssertNotNil(model.blocker(live: true))

        model.settings.speechProvider = .compatible
        model.settings.speechBaseURL = "http://127.0.0.1:9/v1"
        model.settings.translate = true
        model.addFiles([root.appendingPathComponent("A very long lecture file name for the queue.m4a")])
        settle(0.4)
        var record = TranscriptRecord(title: "Saved lecture", source: .file, language: "en", speechModel: "fixture")
        record.segments = (0..<30).map { TranscriptSegment(start: Double($0), end: Double($0 + 1), text: "Lecture line \($0)") }
        record.segments[0].translation = "一句带译文的已保存文本"
        model.records = [record]
        model.queue[0].status = .processing
        model.queue[0].recordID = record.id
        model.queueRunning = true
        model.phase = .files
        var run = FileRun(recordID: record.id, fileName: model.queue[0].url.lastPathComponent, duration: 1800, configuration: model.settings)
        run.stage = .translating
        model.fileRun = run
        settle(0.4)
        model.fileRun = nil
        model.queueRunning = false
        model.phase = .idle
        model.queue[0].status = .completed
        model.records[0].status = .completed
        model.destination = .transcript(record.id)
        model.showsInfo = true
        settle(0.4)
        model.showsInfo = false

        model.destination = .live
        model.showsOptions = true
        settle(0.4)
        model.showsOptions = false
        var live = TranscriptRecord(title: "Session", source: .microphone, language: "en", speechModel: "fixture")
        live.targetLanguage = "zh"
        live.segments = record.segments
        model.records.insert(live, at: 0)
        model.activeRecordID = live.id
        model.phase = .recording
        window.setContentSize(NSSize(width: 1316, height: 855))
        settle(0.4)
        window.setContentSize(minimum)
        model.records[0].segments.append(TranscriptSegment(start: 30, end: 31, text: "Another line."))
        settle(0.4)
        model.phase = .paused
        settle(0.3)
        XCTAssertTrue(window.isVisible)
        XCTAssertLessThanOrEqual(try XCTUnwrap(window.contentView).bounds.width, minimum.width + 1)
        let faults = try invalidSizeReports(since: start)
        XCTAssertTrue(faults.isEmpty, "Invalid control sizes: \(faults.prefix(2))")
    }
}
