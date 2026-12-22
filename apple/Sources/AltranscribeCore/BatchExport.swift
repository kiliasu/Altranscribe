import Foundation

extension TranscriptExport {
    /// A transcript's title as a file name without its extension, the same for one export and for many.
    public static func filename(for title: String) -> String {
        // What a file name can't hold on one system or another, and control characters, become a dash; spaces, tabs
        // and line breaks, however many, one space.
        let refused = Set<Character>(#"\/:*?"<>|"#)
        var name = ""
        var space = false
        for character in title {
            if character.isWhitespace { space = true; continue }
            if space && !name.isEmpty { name.append(" ") }
            space = false
            let control = character.unicodeScalars.contains { $0.properties.generalCategory == .control }
            name.append(refused.contains(character) || control ? "-" : character)
        }
        // A leading full stop would hide the file.
        while name.hasPrefix(".") { name.removeFirst() }
        // File names hold 255 bytes. This leaves room for a number and the extension.
        while name.utf8.count > 230 { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? L("Transcript") : name
    }

    public static func write(_ record: TranscriptRecord, as format: ExportFormat, to url: URL, replacing: Bool = true,
                             language: InterfaceLanguage = .current) throws {
        let data = Data(render(record, as: format, language: language).utf8)
        // `.atomic` always replaces, so a file that must not be replaced is written directly.
        try data.write(to: url, options: replacing ? .atomic : .withoutOverwriting)
    }

    public struct BatchResult: Equatable, Sendable {
        public var files: [URL] = []
        /// The titles of the transcripts that could not be written, and why the first of them could not.
        public var failed: [String] = []
        public var reason: LocalizedText?
        /// Stopped before every transcript was written.
        public var stopped = false
    }

    /// Writes each transcript to a file of its own in `folder`. Transcripts that share a title are
    /// numbered, files already there are never replaced, and one that fails does not stop the others.
    /// `progress` hears how many transcripts are done; a cancelled task stops between two of them.
    public static func write(_ records: [TranscriptRecord], as format: ExportFormat, into folder: URL,
                             language: InterfaceLanguage = .current, progress: (Int) -> Void = { _ in }) -> BatchResult {
        var result = BatchResult()
        // A few dozen transcripts at a time are rendered on every core, then written one after another in their
        // order, so each file gets the same name as when they were done one by one.
        let batch = 32
        for first in stride(from: 0, to: records.count, by: batch) {
            if Task.isCancelled { result.stopped = true; break }
            let slice = Array(records[first..<min(records.count, first + batch)])
            let rendered = RenderedFiles(count: slice.count)
            DispatchQueue.concurrentPerform(iterations: slice.count) {
                rendered.set($0, Data(render(slice[$0], as: format, language: language).utf8))
            }
            for (offset, record) in slice.enumerated() {
                if Task.isCancelled { result.stopped = true; break }
                defer { progress(first + offset + 1) }
                let name = filename(for: record.title)
                var number = 1
                while true {
                    let url = folder.appendingPathComponent((number == 1 ? name : "\(name) \(number)") + "." + format.rawValue)
                    do {
                        // Written directly rather than atomically: a file that is there already must not be replaced.
                        try rendered.data(offset).write(to: url, options: .withoutOverwriting)
                        result.files.append(url)
                    } catch CocoaError.fileWriteFileExists where number < 10_000 {
                        number += 1
                        continue
                    } catch {
                        result.failed.append(record.title)
                        result.reason = result.reason ?? LocalizedText(error: error)
                    }
                    break
                }
            }
            if result.stopped { break }
        }
        return result
    }
}

/// The files of one batch, each written by its own thread into its own place.
private final class RenderedFiles: @unchecked Sendable {
    private var files: [Data]
    private let lock = NSLock()
    init(count: Int) { files = Array(repeating: Data(), count: count) }
    func set(_ index: Int, _ data: Data) { lock.withLock { files[index] = data } }
    func data(_ index: Int) -> Data { lock.withLock { files[index] } }
}
