import Foundation

extension TranscriptExport {
    /// A transcript's title as a file name without its extension, the same for one export and for many.
    public static func filename(for title: String) -> String {
        var name = title.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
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
        for (index, record) in records.enumerated() {
            if Task.isCancelled { result.stopped = true; break }
            defer { progress(index + 1) }
            let name = filename(for: record.title)
            var number = 1
            while true {
                let url = folder.appendingPathComponent((number == 1 ? name : "\(name) \(number)") + "." + format.rawValue)
                do {
                    try write(record, as: format, to: url, replacing: false, language: language)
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
        return result
    }
}
