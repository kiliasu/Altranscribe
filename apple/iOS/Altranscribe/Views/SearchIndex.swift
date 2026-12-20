import Foundation
import AltranscribeCore

/// What a search found in the transcript that was opened from its results: the line that holds the words — none when
/// the title or the summary did — and the words, for the page to go to and mark.
struct SearchReveal: Equatable {
    let record: UUID
    let segment: UUID?
    let query: String
}

/// The library's words folded once — case, accents and width set aside — and kept for each transcript until it
/// changes, so searching reads them without folding them again. Searches run here, off the main thread, and stop as
/// soon as a newer one takes over.
actor SearchIndex {
    private struct Entry {
        let fingerprint: Int
        let titles: String
        /// Each line's words and translation, in the transcript's order.
        let lines: [(text: String, translation: String)]
        let summary: String
    }

    private var entries: [UUID: Entry] = [:]

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The library's groups that hold the words, or nil when a newer search took over meanwhile.
    func sections(_ records: [TranscriptRecord], query: String, active: UUID?, files: [UUID]) -> [LibrarySection]? {
        let folded = Self.fold(query)
        var rows: [UUID: RowInfo] = [:]
        for record in records where record.id != active {
            if Task.isCancelled { return nil }
            if let row = row(record, folded: folded, query: query) { rows[record.id] = row }
        }
        // Transcripts that are gone leave the index with them.
        let ids = Set(records.map(\.id))
        entries = entries.filter { ids.contains($0.key) }
        let found = rows
        return LibrarySection.make(records, query: query, active: active, files: files) { found[$0.id] }
    }

    private func row(_ record: TranscriptRecord, folded: String, query: String) -> RowInfo? {
        let entry = entry(for: record)
        if entry.titles.range(of: folded, options: .literal) != nil { return RowInfo(record) }
        for (index, line) in entry.lines.enumerated() {
            let segment = record.segments[index]
            if line.text.range(of: folded, options: .literal) != nil {
                return RowInfo(record, snippet: RowInfo.snippet(segment.text, query: query), found: segment.id)
            }
            if line.translation.range(of: folded, options: .literal) != nil, let translation = segment.translation {
                return RowInfo(record, snippet: RowInfo.snippet(translation, query: query), found: segment.id)
            }
        }
        if entry.summary.range(of: folded, options: .literal) != nil {
            return RowInfo(record, snippet: RowInfo.snippet(RowInfo.plain(record.summary ?? ""), query: query))
        }
        return nil
    }

    private func entry(for record: TranscriptRecord) -> Entry {
        let fingerprint = Self.fingerprint(record)
        if let entry = entries[record.id], entry.fingerprint == fingerprint { return entry }
        let entry = Entry(fingerprint: fingerprint,
                          titles: Self.fold(record.shownTitle + "\n" + record.title),
                          lines: record.segments.map { (Self.fold($0.text), Self.fold($0.translation ?? "")) },
                          summary: Self.fold(RowInfo.plain(record.summary ?? "")))
        entries[record.id] = entry
        return entry
    }

    /// Changes with the words: the titles, the summary, and each line's length and translation's length.
    private static func fingerprint(_ record: TranscriptRecord) -> Int {
        var hasher = Hasher()
        hasher.combine(record.shownTitle)
        hasher.combine(record.title)
        hasher.combine(record.summary)
        hasher.combine(record.segments.count)
        for segment in record.segments {
            hasher.combine(segment.id)
            hasher.combine(segment.text.utf8.count)
            hasher.combine(segment.translation?.utf8.count ?? -1)
        }
        return hasher.finalize()
    }
}
