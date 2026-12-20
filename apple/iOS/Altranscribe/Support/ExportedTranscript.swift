import CoreTransferable
import UniformTypeIdentifiers
import AltranscribeCore

/// A transcript written out in one of the export formats when it is shared, and not before. The record itself is
/// fetched only then, so a list can offer sharing without holding every transcript's text.
struct ExportedTranscript: Transferable {
    let title: String
    let format: ExportFormat
    let load: @Sendable () async -> TranscriptRecord?

    init(record: TranscriptRecord, format: ExportFormat) {
        title = record.shownTitle
        self.format = format
        load = { record }
    }

    init(title: String, format: ExportFormat, load: @escaping @Sendable () async -> TranscriptRecord?) {
        self.title = title
        self.format = format
        self.load = load
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { try await SentTransferredFile($0.write()) }
            .exportingCondition { $0.format == .text }
        FileRepresentation(exportedContentType: UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText) {
            try await SentTransferredFile($0.write())
        }
        .exportingCondition { $0.format == .markdown }
        FileRepresentation(exportedContentType: .html) { try await SentTransferredFile($0.write()) }
            .exportingCondition { $0.format == .html }
        FileRepresentation(exportedContentType: UTType(filenameExtension: "srt", conformingTo: .plainText) ?? .plainText) {
            try await SentTransferredFile($0.write())
        }
        .exportingCondition { $0.format == .subtitles }
        FileRepresentation(exportedContentType: UTType(filenameExtension: "vtt", conformingTo: .plainText) ?? .plainText) {
            try await SentTransferredFile($0.write())
        }
        .exportingCondition { $0.format == .webVTT }
    }

    /// The file, named after the transcript, in a folder of its own so two exports never meet.
    func write() async throws -> URL {
        guard let record = await load() else { throw CocoaError(.fileNoSuchFile) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Export", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = record.shownTitle.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let url = folder.appendingPathComponent(name.isEmpty ? "Transcript" : name).appendingPathExtension(format.rawValue)
        try TranscriptExport.render(record, as: format).write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
