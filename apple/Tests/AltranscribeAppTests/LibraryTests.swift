import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

/// The library around a session: what a dropped folder adds, what the search keeps, what a transcript's
/// commands need before they run, how the notice above Start wraps, and how the bar and the sidebar's rows look.
@MainActor final class LibraryTests: XCTestCase {
    private func temporaryModel() -> (AppModel, URL) {
        let root = temporaryRoot()
        return (AppModel(paths: AppPaths(root: root)), root)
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

        XCTAssertEqual(AppModel.mediaFiles(at: folder).map(\.lastPathComponent), ["lecture 2.m4a", "lecture 10.m4a", "seminar.mp4"],
                       "Audio and video only, in the order Finder lists them")
        XCTAssertEqual(AppModel.mediaFiles(at: single), [single], "A file stands for itself, whatever its type")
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

        let reopened = AppModel(paths: model.paths)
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

    /// Typing on narrows the search to what matched before; any other change searches everything again. A
    /// transcript that gains the words while the search narrows is still found.
    func testTypingOnNarrowsTheSearchWithoutLosingAnything() {
        let (model, _) = temporaryModel()
        let lines = ["the transistor switches", "a transformer steps the voltage", "nothing here"]
        model.records = (0..<90).map { index in
            var record = TranscriptRecord(title: "Lecture \(index)", source: .file, language: "en", speechModel: "tiny")
            record.segments = [TranscriptSegment(start: 0, end: 4, text: lines[index % 3])]
            return record
        }
        func shown() -> Set<String> { Set(model.filteredRecords.map { $0.segments[0].text }) }
        model.search = "tra"
        XCTAssertEqual(shown(), [lines[0], lines[1]]); XCTAssertEqual(model.filteredRecords.count, 60)
        model.search = "trans"
        XCTAssertEqual(shown(), [lines[0], lines[1]])
        model.search = "transi"
        XCTAssertEqual(shown(), [lines[0]]); XCTAssertEqual(model.filteredRecords.count, 30)
        // The text arrives in a transcript the shorter search had already passed over.
        model.records[2].segments[0].text = "a transistor radio"
        XCTAssertEqual(model.filteredRecords.count, 31)
        model.search = "transistor"
        XCTAssertEqual(model.filteredRecords.count, 31)
        model.search = "volt"
        XCTAssertEqual(shown(), [lines[1]], "A different search looks through everything again")
        model.search = ""
        XCTAssertEqual(model.filteredRecords.count, 90)
    }

    func testSearchFollowsATranscriptWhoseTextChanges() {
        let (model, _) = temporaryModel()
        var first = TranscriptRecord(title: "Networks", source: .microphone, language: "en", speechModel: "tiny")
        first.segments = [TranscriptSegment(start: 0, end: 4, text: "A subnet mask marks the dividing line")]
        var second = TranscriptRecord(title: "Weekly sync", source: .system, language: "en", speechModel: "tiny")
        second.segments = [TranscriptSegment(start: 0, end: 4, text: "Nothing about addresses yet")]
        model.records = [first, second]
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id, second.id])

        model.search = "subnet"
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id])
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id], "Asked again, as the sidebar does with every word")
        // A running session adds the word to the other transcript.
        model.records[1].segments.append(TranscriptSegment(start: 5, end: 9, text: "Now the subnet comes up"))
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id, second.id])
        // A line still being recognized grows in place.
        model.records[1].segments[1].text = "Now the network comes up"
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id])
        model.records[1].segments[1].translation = "现在说到 subnet"
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id, second.id])
        model.search = "delayed"
        XCTAssertTrue(model.filteredRecords.isEmpty)
        model.records[1].segments[0].translation = "The delayed translation"
        XCTAssertEqual(model.filteredRecords.map(\.id), [second.id])
        model.records[1].segments[0].translation = nil
        XCTAssertTrue(model.filteredRecords.isEmpty)
        model.records[1].summary = "delayEd"
        XCTAssertEqual(model.filteredRecords.map(\.id), [second.id])
        model.records[1].summary = "unheard"
        XCTAssertTrue(model.filteredRecords.isEmpty, "A same-length replacement summary can change a match")
        model.search = "subnet"
        model.records[0].title = "Renamed"; model.records[0].segments = []
        XCTAssertEqual(model.filteredRecords.map(\.id), [second.id])
        model.search = "renamed"
        XCTAssertEqual(model.filteredRecords.map(\.id), [first.id], "Another search starts afresh")
        model.search = ""
        XCTAssertEqual(model.filteredRecords.count, 2)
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

    func testTranslatingOrSummarizingAgainNamesWhatIsMissing() {
        let (model, _) = temporaryModel()
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
        record.segments = [TranscriptSegment(start: 0, end: 4, text: "A line")]
        model.records = [record]
        model.settings.textProvider = .anthropic; model.settings.textModel = ""; model.settings.textModelOverride = nil
        for summary in [true, false] {
            model.error = nil
            model.postProcess(record, summary: summary)
            XCTAssertEqual(model.error, LocalizedText("Translation or summary needs a text model."))
            XCTAssertFalse(model.busy, "Nothing starts, and no saved key is read")
        }
        let target = model.settings.targetLanguage
        model.postProcess(record, summary: false, into: "ja")
        XCTAssertEqual(model.settings.targetLanguage, target, "Translating a saved transcript leaves the next session's language as it was")
        model.error = nil
        model.settings.textModel = "claude-haiku-5-5"
        model.postProcess(TranscriptRecord(title: "Empty", source: .microphone, language: "en", speechModel: "tiny"), summary: true)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy, "A transcript without text has nothing to send")
    }

    func testSearchedWordsAreMarkedTheWayTheSearchFindsThem() {
        func found(_ words: String, in text: String) -> [String] {
            SearchHighlight.ranges(of: words, in: text).map { String(text[$0]) }
        }
        XCTAssertEqual(found("subnet", in: "A Subnet mask, a SUBNET, and subnets."), ["Subnet", "SUBNET", "subnet"])
        XCTAssertEqual(found("cafe", in: "The café and the CAFE"), ["café", "CAFE"], "Accents and case do not matter, as in the sidebar")
        XCTAssertEqual(found("子网", in: "子网掩码把地址分成网络和主机两部分，子网由此而来。"), ["子网", "子网"])
        XCTAssertEqual(found("aa", in: "aaaa"), ["aa", "aa"], "Matches do not overlap")
        XCTAssertEqual(found("", in: "Anything"), [])
        XCTAssertEqual(found("absent", in: "Nothing here"), [])
        let marked = SearchHighlight.marked("A Subnet mask", "subnet")
        XCTAssertEqual(String(marked.characters), "A Subnet mask", "Marking changes no text")
        XCTAssertEqual(marked.runs.filter { $0.backgroundColor != nil }.map { String(marked[$0.range].characters) }, ["Subnet"])
        XCTAssertEqual(SearchHighlight.marked("Plain", "").runs.count, 1)

        var record = TranscriptRecord(title: "Subnet lecture", source: .microphone, language: "en", speechModel: "tiny")
        record.segments = [TranscriptSegment(start: 0, end: 4, text: "An introduction"), TranscriptSegment(start: 4, end: 8, text: "Then the mask"),
                           TranscriptSegment(start: 8, end: 12, text: "And the subnet")]
        record.segments[1].translation = "然后是 Subnet 掩码"
        XCTAssertEqual(SearchHighlight.firstLine(with: "subnet", in: record), record.segments[1].id, "A translation counts")
        XCTAssertNil(SearchHighlight.firstLine(with: "lecture", in: record), "Words only in the title leave the transcript where it is")
        XCTAssertNil(SearchHighlight.firstLine(with: "", in: record))
    }

    /// The notice above Start wraps like words: rows fill up in turn, and an item wider than a row has one of its own.
    func testFlowRowsFillUpInTurn() {
        XCTAssertEqual(FlowLayout.rowLengths([181, 160, 105, 142], in: 580, spacing: 8), [3, 1])
        XCTAssertEqual(FlowLayout.rowLengths([181, 160, 105, 142], in: 150, spacing: 8), [1, 1, 1, 1])
        XCTAssertEqual(FlowLayout.rowLengths([181, 160], in: .infinity, spacing: 8), [2])
        XCTAssertEqual(FlowLayout.rowLengths([], in: 580, spacing: 8), [0])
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

    /// A failed transcript's row keeps its red wash under the selection, a press and the pointer; other rows have none.
    func testFailedRowsKeepTheirWashUnderEveryVeil() {
        func check(_ fill: SidebarRowFill, _ wash: Color?, _ veil: Color, _ message: String = "") {
            XCTAssertEqual(fill.wash, wash, message)
            XCTAssertEqual(fill.veil, veil, message)
        }
        for failed in [false, true] {
            let wash: Color? = failed ? .rowFailed : nil
            check(SidebarRowFill(failed: failed, selected: false, hovering: false, pressed: false), wash, .clear)
            check(SidebarRowFill(failed: failed, selected: false, hovering: true, pressed: false), wash, .rowHover)
            check(SidebarRowFill(failed: failed, selected: false, hovering: true, pressed: true), wash, .rowPressed)
            check(SidebarRowFill(failed: failed, selected: true, hovering: true, pressed: true), wash, .rowSelected, "The selection is the strongest veil")
        }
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
        XCTAssertEqual(RecentCard.make(records, files: false, limit: 0), [])
        XCTAssertEqual(RecentCard.excerpt(records[1]), "First line of Lecture and more", "The first lines, on one line")
        XCTAssertEqual(RecentCard.excerpt(records[4]), "A short summary.", "The summary comes first")
        var long = record("Long", .microphone)
        long.segments = (0..<200).map { TranscriptSegment(start: Double($0), end: Double($0) + 1, text: "word word word word") }
        XCTAssertLessThanOrEqual(RecentCard.excerpt(long).count, 240)
        XCTAssertEqual(ShelfRows.count(height: 448, fixed: 136), 2)
        XCTAssertEqual(ShelfRows.count(height: 688, fixed: 136), 3)
        XCTAssertEqual(ShelfRows.count(height: 300, fixed: 136), 1, "At least one row")
        XCTAssertEqual(ShelfRows.count(height: 1200, fixed: 136), 3, "At most three rows")
    }

    func testBatchExportStartsFromWhatIsSelectedAndWritesCurrentText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(paths: AppPaths(root: root))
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
        app.search = "biology"; app.chooseBatchExport()
        XCTAssertEqual(app.batchExport?.selection, [ids[0], ids[2]], "A search chooses what it found")
        XCTAssertEqual(app.batchExport?.items.count, 3)

        // The list was taken when the sheet opened; the text is the transcript's own at the moment of writing.
        app.records[0].segments[0].text = "Edited since"
        app.records.remove(at: 1)
        var progress: [Int] = []
        let result = await app.export(ids, format: .text, into: folder) { progress.append($0) }
        XCTAssertNil(app.error, "The sheet says how it went; nothing is left for the window's alert")
        XCTAssertEqual(result.files.map(\.lastPathComponent), ["Biology.txt", "Biology 2.txt"])
        XCTAssertTrue(try String(contentsOf: result.files[0], encoding: .utf8).contains("Edited since"))
        for _ in 0..<100 where progress.max() != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(progress.max(), 2, "Progress reaches every transcript")

        let missing = await app.export([ids[0]], format: .text, into: root.appendingPathComponent("Gone"))
        XCTAssertTrue(missing.files.isEmpty)
        XCTAssertEqual(missing.failed, ["Biology"]); XCTAssertNotNil(missing.reason)
    }
}

