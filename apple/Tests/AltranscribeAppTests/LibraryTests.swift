import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

@MainActor final class LibraryTests: XCTestCase {
    private func temporaryModel() -> (AppModel, URL) {
        let root = temporaryRoot()
        let keys = ServiceKeys(read: { _ in "" }, contains: { _ in false })
        return (AppModel(paths: AppPaths(root: root), serviceKeys: keys), root)
    }

    func testDroppedFolderAddsItsAudioAndVideoInOrder() throws {
        let (model, root) = temporaryModel()
        let folder = root.appendingPathComponent("Lectures", isDirectory: true)
        let nested = folder.appendingPathComponent("Week 2", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for name in ["lecture 10.m4a", "lecture 2.m4a", "notes.txt", ".hidden.mp3", "Week 2/seminar.mp4", "Week 2/slides.pdf"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        let single = root.appendingPathComponent("interview.wav")
        try Data("x".utf8).write(to: single)

        XCTAssertEqual(AppModel.mediaFiles(at: URL(string: "https://example.com/a.mp3")!), [])

        model.addFiles([folder, single, single])
        XCTAssertEqual(model.queue.map(\.url.lastPathComponent), ["lecture 2.m4a", "lecture 10.m4a", "seminar.mp4", "interview.wav"])
        XCTAssertEqual(model.destination, .files)
    }

    func testOlderImportsRecoverTheMediaDurationAndKeepItWhenTheSourceIsMoved() async throws {
        let (model, root) = temporaryModel()
        let audio = root.appendingPathComponent("speech-with-trailing-silence.wav")
        try WaveEncoder.encode([Float](repeating: 0, count: 48_000)).write(to: audio)
        var legacy = TranscriptRecord(title: "Lecture", source: .file, language: "en", speechModel: "tiny")
        legacy.sourcePath = audio.path; legacy.status = .completed
        legacy.segments = [TranscriptSegment(start: 0, end: 1, text: "Opening")]
        var missing = legacy
        missing.id = UUID(); missing.sourcePath = root.appendingPathComponent("missing.wav").path
        var overestimated = legacy
        overestimated.id = UUID(); overestimated.segments[0].end = 4
        try model.store.save(legacy); try model.store.save(missing); try model.store.save(overestimated)

        let reopened = AppModel(paths: model.paths, serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        await reopened.restoreFileDurations()
        XCTAssertEqual(reopened.records.first { $0.id == legacy.id }?.duration, 3)
        try FileManager.default.removeItem(at: audio)
        let saved = try model.store.load().records
        XCTAssertEqual(saved.first { $0.id == legacy.id }?.duration, 3)
        XCTAssertEqual(saved.first { $0.id == legacy.id }?.segments, legacy.segments)
        XCTAssertEqual(saved.first { $0.id == overestimated.id }?.duration, 3)
        XCTAssertEqual(saved.first { $0.id == missing.id }?.duration, 1)
        XCTAssertNil(saved.first { $0.id == missing.id }?.recordingDuration)
        XCTAssertNil(reopened.error)
    }

    func testSearchAndHighlightFollowEditsAsTheQueryNarrows() {
        let (model, _) = temporaryModel()
        var first = TranscriptRecord(title: "Networks", source: .microphone, language: "en", speechModel: "test")
        first.segments = [TranscriptSegment(start: 0, end: 4, text: "A Subnet mask")]
        var second = TranscriptRecord(title: "Lecture", source: .system, language: "en", speechModel: "test")
        second.segments = [TranscriptSegment(start: 0, end: 4, text: "A subscriber")]
        model.records = [first, second]
        func matches() -> [UUID] { model.filteredRecords.map(\.id) }
        model.search = "sub"
        XCTAssertEqual(matches(), [first.id, second.id])
        model.search = "subnet"
        XCTAssertEqual(matches(), [first.id])
        let line = TranscriptSegment(start: 5, end: 7, text: "Now the subnet comes up")
        model.records[1].segments.append(line)
        XCTAssertEqual(matches(), [first.id, second.id])
        model.records[1].segments[1].text = "Now the router comes up"
        XCTAssertEqual(matches(), [first.id])
        let translation = "这里谈到 SUBNET 和 subnet"
        model.records[1].segments[1].translation = translation
        XCTAssertEqual(matches(), [first.id, second.id])
        XCTAssertEqual(SearchHighlight.firstLine(with: model.search, in: model.records[1]), line.id)
        let marked = SearchHighlight.marked(translation, model.search)
        XCTAssertEqual(String(marked.characters), translation)
        XCTAssertEqual(marked.runs.filter { $0.backgroundColor != nil }.map { String(marked[$0.range].characters) }, ["SUBNET", "subnet"])
        model.search = "cafe"
        model.records[1].summary = "Café"
        XCTAssertEqual(matches(), [second.id])
        model.records[1].summary = "Tea!"
        XCTAssertTrue(matches().isEmpty)
        model.records[0].title = "Café"
        XCTAssertEqual(matches(), [first.id])
        XCTAssertNil(SearchHighlight.firstLine(with: model.search, in: model.records[0]))
        model.search = ""
        XCTAssertEqual(matches(), [first.id, second.id])
    }

    func testOpenSidebarRegroupsOnDayChangeAndWake() throws {
        let (model, _) = temporaryModel()
        // Change only this test process's calendar. At 18:00 both records are from today;
        // at 06:00 the older one is from yesterday and the sidebar needs another section.
        let now = Date.now, previousZone = NSTimeZone.default
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let hour = utc.component(.hour, from: now)
        func zone(at localHour: Int) -> TimeZone {
            TimeZone(secondsFromGMT: ((localHour - hour + 36) % 24 - 12) * 3600)!
        }
        NSTimeZone.default = zone(at: 18)
        defer { NSTimeZone.default = previousZone }
        var recent = TranscriptRecord(title: "Recent", source: .file, language: "en", speechModel: "test")
        var older = TranscriptRecord(title: "Older", source: .file, language: "en", speechModel: "test")
        recent.createdAt = now; older.createdAt = now.addingTimeInterval(-12 * 3600)
        model.records = [recent, older]
        let window = NSWindow(contentViewController: NSHostingController(rootView: ContentView(model: model)))
        window.setContentSize(NSSize(width: 1240, height: 800)); window.orderFront(nil)
        defer { window.close() }
        settle(0.3)
        func groups() -> Int { RecordGroup.make(model.filteredRecords, now: model.today).count }
        let initial = groups()
        NSTimeZone.default = zone(at: 6)
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        settle(0.3)
        XCTAssertEqual(groups(), initial + 1)
        NSTimeZone.default = zone(at: 18)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        settle(0.3)
        XCTAssertEqual(groups(), initial)
    }

    /// The capture bar stays one row from a wide window down to the narrowest page, the 860-point window beside the
    /// 270-point sidebar, and the notice above Start never changes its height, so the page does not move for it.
    func testCaptureBarStaysOneRowDownToTheNarrowestPage() {
        let (model, _) = temporaryModel()
        model.settings.speechProvider = .appleSpeech
        model.settings.translate = true; model.settings.summarize = true; model.settings.textModel = "a-text-model"
        for live in [true, false] {
            let bar = NSHostingController(rootView: CaptureBar(model: model, live: live).docked())
            let wide = bar.sizeThatFits(in: CGSize(width: 1_000, height: 400))
            let narrow = bar.sizeThatFits(in: CGSize(width: 590, height: 400))
            XCTAssertLessThanOrEqual(narrow.width, 590)
            XCTAssertEqual(narrow.height, wide.height, live ? "live" : "files")
            // An engine that is ready, and no text model for the summary: the notice says so above Start.
            model.settings.speechProvider = .gemini; model.settings.textModel = ""
            XCTAssertNotNil(model.blocker(live: live))
            XCTAssertEqual(bar.sizeThatFits(in: CGSize(width: 590, height: 400)).height, wide.height, "The notice stands over the page")
            model.settings.speechProvider = .appleSpeech; model.settings.textModel = "a-text-model"
        }
    }

    func testSelectionDoesNotHideTheFailureIndicator() {
        let failed = SidebarRowFill(failed: true, selected: true, hovering: true, pressed: true)
        XCTAssertEqual(failed.wash, .rowFailed)
        XCTAssertEqual(failed.veil, .rowSelected)
        XCTAssertNil(SidebarRowFill(failed: false, selected: true, hovering: true, pressed: true).wash)
    }

    /// A start page's cards: the newest finished transcripts of its kind, in order, at most as many as asked for, with
    /// a short excerpt from the summary or the first lines.
    func testStartPageCardsShowTheNewestOfTheirKind() {
        func record(_ title: String, _ source: AudioSource, _ status: RecordStatus = .completed, summary: String? = nil) -> TranscriptRecord {
            var record = TranscriptRecord(title: title, source: source, language: "en", speechModel: "test")
            record.status = status
            record.summary = summary
            record.segments = [TranscriptSegment(start: 0, end: 2, text: "First line\nof \(title)"), TranscriptSegment(start: 2, end: 4, text: "and more")]
            return record
        }
        let records = [record("Recording now", .microphone, .inProgress), record("Lecture", .microphone), record("Podcast", .file),
                       record("Meeting", .system, .failed), record("Call", .microphone, summary: "A short summary.")]
        XCTAssertEqual(RecentCard.make(records, files: false, limit: 6).map(\.title), ["Lecture", "Meeting", "Call"],
                       "Live sessions only, newest first, none still being recorded")
        XCTAssertEqual(RecentCard.make(records, files: true, limit: 6).map(\.title), ["Podcast"])
        XCTAssertEqual(RecentCard.make(records, files: false, limit: 2).map(\.title), ["Lecture", "Meeting"])
        XCTAssertEqual(RecentCard.excerpt(records[1]), "First line of Lecture and more", "The first lines, on one line")
        XCTAssertEqual(RecentCard.excerpt(records[4]), "A short summary.", "The summary comes first")
        XCTAssertEqual(ShelfRows.count(height: 300, fixed: 136), 1, "At least one row")
        XCTAssertEqual(ShelfRows.count(height: 1200, fixed: 136), 3, "At most three rows")
    }

    func testBatchExportStartsFromWhatIsSelectedAndWritesCurrentText() async throws {
        let (app, root) = temporaryModel()
        let folder = root.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        app.records = ["Biology", "Chemistry", "Biology"].map { title in
            var record = TranscriptRecord(title: title, source: .microphone, language: "en", speechModel: "test")
            record.segments = [TranscriptSegment(start: 0, end: 1, text: "About \(title)")]
            return record
        }
        let ids = app.records.map(\.id)
        app.chooseBatchExport()
        XCTAssertEqual(app.batchExport?.items.map(\.id), ids); XCTAssertEqual(app.batchExport?.selection, [])
        app.destination = .transcript(ids[1]); app.chooseBatchExport()
        XCTAssertEqual(app.batchExport?.selection, [ids[1]], "The transcript on screen is the first one chosen")
        app.chooseBatchExport(including: ids[2])
        XCTAssertEqual(app.batchExport?.selection, [ids[2]])
        app.search = "no matches"
        app.chooseBatchExport()
        XCTAssertEqual(app.batchExport?.selection, [])
        app.search = "biology"
        app.chooseBatchExport()
        let request = try XCTUnwrap(app.batchExport)
        XCTAssertEqual(request.selection, [ids[0], ids[2]])
        XCTAssertEqual(request.items.map(\.id), [ids[0], ids[2], ids[1]])
        let snapshot = app.exportRecords([ids[0]])
        app.records[0].segments[0].text = "Edited since"
        XCTAssertEqual(snapshot.first?.segments.first?.text, "About Biology")
        app.records.remove(at: 1)
        var progress: [Int] = []
        let result = await app.export(ids, format: .text, into: folder) { progress.append($0) }
        XCTAssertNil(app.error, "The sheet says how it went; nothing is left for the window's alert")
        XCTAssertEqual(result.files.map(\.lastPathComponent), ["Biology.txt", "Biology 2.txt"])
        XCTAssertTrue(try String(contentsOf: result.files[0], encoding: .utf8).contains("Edited since"))
        for _ in 0..<100 where progress.max() != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(progress.max(), 2, "Progress reaches every transcript")
    }
}
