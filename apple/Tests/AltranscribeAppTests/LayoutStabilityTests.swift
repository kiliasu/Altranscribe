import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

/// The main window with the inspector open, at its smallest and its full size, on each page and in each state a
/// page can be in. A layout feedback loop makes AppKit raise "more Update Constraints in Window passes than there are
/// views", which XCTest reports here instead of the app crashing. The loop itself can need the app's scene window, so
/// its cause is checked too: SwiftUI reports an AppKit control that had to be given a size it cannot have, which a
/// transition that scales a page did on every frame.
@MainActor final class LayoutStabilityTests: XCTestCase {
    override func setUp() async throws {
        // The inspector reads API keys; keep them away from the person's real Keychain items.
        KeychainStore.service = "app.altranscribe.mac.api.tests"
    }

    func testEveryPageAndStateSettlesAtTheSmallestAndFullWindow() throws {
        let start = Date()
        let configurations: [(String, (inout AppSettings) -> Void)] = [
            ("cloud translation", { $0.speechProvider = .compatible; $0.speechBaseURL = "https://api.openai.com/v1"; $0.translate = true
                                    $0.cloudDirectTranslation = false }),
            ("missing models", { $0.speechProvider = .whisper; $0.modelPath = ""; $0.summarize = true; $0.textModel = "" })
        ]
        // The inspector's advanced audio options open too: its longest labels.
        let advanced = UserDefaults.standard.object(forKey: "inspectorAdvanced")
        UserDefaults.standard.set(true, forKey: "inspectorAdvanced")
        defer { UserDefaults.standard.set(advanced, forKey: "inspectorAdvanced") }
        withInspectorShown {
            for size in [NSSize(width: 860, height: 600), NSSize(width: 1316, height: 855)] {
                for (name, configure) in configurations {
                    let root = temporaryRoot()
                    let model = AppModel(paths: AppPaths(root: root))
                    configure(&model.settings)
                    var record = TranscriptRecord(title: "Saved lecture", source: .file, language: "en", speechModel: "nemotron-en-0.6b")
                    record.segments = (0..<12).map { TranscriptSegment(start: Double($0) * 5, end: Double($0) * 5 + 5, text: "Line \($0) of a long lecture") }
                    record.segments[0].translation = "一句带译文的已保存文本"
                    record.status = .completed
                    model.records = [record]
                    let window = mainWindow(model, size: size)
                    settle(0.4)
                    for destination in [Destination.files, .live, .transcript(record.id)] {
                        model.destination = destination
                        settle(0.45)
                    }
                    XCTAssertTrue(window.isVisible, "\(name) at \(size)")
                    guard name == "cloud translation" else { continue }
                    // Inspector rows and the notice above Start come and go as the engine and text processing change.
                    model.destination = .live
                    model.settings.translate = false; model.settings.speechProvider = .nemotron
                    settle(0.4)
                    model.settings.summarize = true; model.settings.textModel = ""
                    settle(0.4)
                    model.settings.translate = true; model.settings.speechProvider = .compatible
                    settle(0.4)
                    // The files page hands its drop target over to the queue, then to the file being transcribed and back.
                    model.addFiles([root.appendingPathComponent("A very long lecture file name for the queue.m4a"),
                                    root.appendingPathComponent("next.wav")])
                    settle(0.4)
                    model.queue[0].status = .processing; model.queue[0].recordID = record.id
                    model.queueRunning = true; model.phase = .files
                    var run = FileRun(recordID: record.id, fileName: model.queue[0].url.lastPathComponent, duration: 1_800, configuration: model.settings)
                    run.processed = 60
                    model.fileRun = run
                    settle(0.4)
                    for stage: FileRun.Stage in [.translating, .summarizing, .transcribing] {
                        model.fileRun?.stage = stage
                        model.fileRun?.processed += 120
                        settle(0.3)
                    }
                    model.fileRun = nil; model.queueRunning = false; model.phase = .idle
                    for status: QueueStatus in [.completed, .failed] {
                        model.queue[0].status = status
                        settle(0.3)
                    }
                    model.queue.map(\.id).forEach(model.removeQueued)
                    settle(0.4)
                    XCTAssertTrue(window.isVisible, "states at \(size)")
                }
            }
        }
        let faults = try invalidSizeReports(since: start)
        XCTAssertTrue(faults.isEmpty, "SwiftUI reported \(faults.count) invalid control sizes, such as: \(faults.prefix(2))")
    }

    /// A session's transcript on the live page, over each state of the bar under it, while the window is
    /// resized down to its minimum and back. The bar's size feeds the minimum width of the window's columns:
    /// a bar that reported more than it needs made the window require more room than its minimum size
    /// allows, and AppKit looped through layout passes until it stopped the app.
    func testLivePageSettlesWhileTheWindowResizes() throws {
        withInspectorShown {
            // Idle after a finished session is the bar's widest state; recording and paused are its busiest.
            for phase: SessionPhase in [.idle, .recording, .paused, .finishing] {
                let model = AppModel(paths: AppPaths(root: temporaryRoot()))
                model.settings.translate = true
                var record = TranscriptRecord(title: "Session", source: .microphone, language: "en", speechModel: "fixture")
                record.targetLanguage = "zh"
                record.segments = (0..<80).map { index in
                    var line = TranscriptSegment(start: Double(index) * 6, end: Double(index) * 6 + 6,
                                                 text: "Line \(index) of a session whose transcript stays on the live page after it ends.")
                    line.translation = "会话结束后仍留在实时页面上的文稿的第 \(index) 行。"
                    return line
                }
                model.records = [record]; model.activeRecordID = record.id
                model.phase = phase; model.destination = .live
                let window = mainWindow(model, size: NSSize(width: 1180, height: 780))
                settle(0.4)
                for size in [NSSize(width: 860, height: 600), NSSize(width: 1316, height: 855), NSSize(width: 900, height: 640)] {
                    window.setContentSize(size)
                    settle(0.3)
                    // Text keeps arriving while the window changes size.
                    if phase == .recording { model.records[0].segments.append(TranscriptSegment(start: 600, end: 606, text: "Another line.")) }
                    settle(0.15)
                }
                XCTAssertTrue(window.isVisible, "\(phase)")
            }
        }
    }
}
