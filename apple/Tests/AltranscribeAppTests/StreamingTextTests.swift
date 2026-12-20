import XCTest
import SwiftUI
@testable import Altranscribe
import AltranscribeCore

@MainActor private final class StreamingFixture: ObservableObject {
    @Published var text = "Stable "
    @Published var visible = true
}

private struct StreamingFixtureView: View {
    @ObservedObject var fixture: StreamingFixture
    let animated: Bool
    var body: some View {
        Group {
            if fixture.visible { StreamingText(fixture.text, active: animated) }
        }
            .font(.system(size: 24, design: .monospaced))
            .foregroundStyle(.black)
            .frame(width: 420, height: 100, alignment: .topLeading)
            .padding(12)
            .background(.white)
    }
}

@MainActor final class StreamingTextTests: XCTestCase {
    func testStreamingChangesKeepPrefixAndLayoutStableWithoutDelayingFinalText() throws {
        _ = NSApplication.shared
        XCTAssertEqual(StreamingText.commonPrefix("👨‍👩‍👧‍👦 and", "👨‍👩‍👧‍👦 or"), 2)
        XCTAssertEqual(StreamingText.commonPrefix("café", "cafe\u{301}!"), 4)

        for reduced in [false, true] {
            let fixture = StreamingFixture()
            let host = NSHostingView(rootView: StreamingFixtureView(fixture: fixture, animated: !reduced))
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 444, height: 124),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            settle(0.2)
            let frame = window.frame
            fixture.text = "Stable words"
            settle(0.04)
            let early = try snapshot(host)
            settle(0.22)
            let final = try snapshot(host)
            XCTAssertEqual(window.frame, frame, "Streaming must not resize the native window")
            XCTAssertEqual(early.size, final.size, "Animation must not change the layout's measured size")
            XCTAssertEqual(try pixels(early, width: 80), try pixels(final, width: 80), "Previously displayed letters must not flash")
            if reduced {
                XCTAssertEqual(try pixels(early), try pixels(final), "Disabled effects must show complete text immediately")
                continue
            }
            XCTAssertNotEqual(try pixels(early), try pixels(final), "The appended suffix must actually animate")

            // Revisions can arrive before an earlier animation completes; no queued typing may restore stale text.
            fixture.text = "Stable words that were wrong"
            settle(0.03)
            fixture.text = "Stable corrected 中文 👨‍👩‍👧‍👦"
            settle(0.03)
            fixture.text = "Stable final"
            settle(0.25)
            let latest = try snapshot(host)
            settle(0.25)
            XCTAssertEqual(try pixels(latest), try pixels(snapshot(host)), "An older update must not reappear")

            // A window may stop rendering while hidden. Returning must not replay an old suffix.
            fixture.text = "Stable background words"
            settle(0.03)
            window.orderOut(nil)
            settle(0.3)
            window.orderFront(nil)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            settle(0.02)
            let returned = try snapshot(host)
            settle(0.22)
            XCTAssertEqual(try pixels(returned), try pixels(snapshot(host)), "Returning from the background must show settled text")
            fixture.visible = false
            settle(0.03)
            fixture.visible = true
            settle(0.02)
            let reappeared = try snapshot(host)
            settle(0.22)
            XCTAssertEqual(try pixels(reappeared), try pixels(snapshot(host)), "Recycled transcript rows must not replay their entrance")
        }
    }

    func testCaptionsKeepTheLastTranslationThroughRevisionsAndRollover() throws {
        _ = NSApplication.shared
        let model = AppModel(paths: AppPaths(root: temporaryRoot()),
                             serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        model.settings.captionSize = 22
        model.phase = .paused // A steady status dot for the bitmap comparison.
        model.settings.captionSentenceCount = 1
        model.settings.captionTranslationOnly = true
        var record = TranscriptRecord(title: "Captions", source: .microphone, language: "en", speechModel: "fixture")
        record.targetLanguage = "zh"
        record.segments = [TranscriptSegment(start: 0, end: 2, text: "First sentence.")]
        model.records = [record]; model.activeRecordID = record.id
        let main = NSWindow(contentViewController: NSHostingController(rootView: NavigationStack { LiveView(model: model) }))
        main.isReleasedWhenClosed = false
        main.setContentSize(NSSize(width: 860, height: 580)); main.orderFront(nil)
        let captions = CaptionWindow(model: model)
        model.captions = captions
        captions.show()
        let panel = try XCTUnwrap(NSApp.windows.first { $0.delegate === captions })
        defer { main.close(); panel.close(); model.captions = nil }
        // Inspect only the hosting view, without the desktop or the contents behind the glass.
        panel.setContentSize(NSSize(width: 420, height: 200))
        let host = try XCTUnwrap(panel.contentView?.subviews.first)
        settle(0.7)
        let waiting = try pixels(snapshot(host))

        model.records[0].segments[0].translation = "第一句译文。"
        settle(0.8)
        let first = try pixels(snapshot(host))
        XCTAssertNotEqual(waiting, first)
        model.records[0].segments.append(TranscriptSegment(start: 2, end: 4, text: "Next sentence."))
        settle(0.8)
        XCTAssertEqual(try pixels(snapshot(host)), first)
        model.records[0].segments[1].translation = "接下来讨论本周的预算。"
        settle(0.8)
        XCTAssertNotEqual(try pixels(snapshot(host)), first)
        XCTAssertEqual(model.currentCaption?.translation, "接下来讨论本周的预算。")

        let frame = main.frame
        model.phase = .recording
        model.settings.captionTranslationOnly = false
        model.settings.captionSentenceCount = 2
        var line = TranscriptSegment(start: 4, end: 6, text: "Final item.")
        line.translation = "最后"
        line.translationIsProvisional = true
        model.records[0].segments.append(line)
        settle(0.1)
        model.records[0].segments[2].translation = "最后一项。"
        model.records[0].segments[2].translationIsProvisional = nil
        model.settings.captionSize = 36
        settle(0.5)
        XCTAssertEqual(main.frame, frame)
        XCTAssertEqual(panel.frame.width, 420, accuracy: 1)
        XCTAssertEqual(model.captionSegments.compactMap(\.translation), ["接下来讨论本周的预算。", "最后一项。"])
        model.phase = .idle
        XCTAssertTrue(model.captionSegments.isEmpty)
    }

    private func snapshot(_ view: NSView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    private func pixels(_ image: NSBitmapImageRep, width: Int? = nil) throws -> Data {
        let bytes = try XCTUnwrap(image.bitmapData)
        var data = Data()
        let rowSize = width.map { min($0, image.pixelsWide) * image.bitsPerPixel / 8 } ?? image.bytesPerRow
        for y in 0..<image.pixelsHigh { data.append(bytes.advanced(by: y * image.bytesPerRow), count: rowSize) }
        return data
    }
}
