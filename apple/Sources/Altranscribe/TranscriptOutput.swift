import Foundation
import AltranscribeCore

/// Recognition can succeed while an optional text operation fails or is stopped.
/// Derive what is missing from the transcript so reopening, exporting and retrying agree.
struct TextGaps: OptionSet, Sendable {
    let rawValue: Int
    static let translation = TextGaps(rawValue: 1)
    static let summary = TextGaps(rawValue: 2)

    var message: String? {
        switch self {
        case [.translation, .summary]: L("Transcript ready. Translation and summary incomplete.")
        case .translation: L("Transcript ready. Translation incomplete.")
        case .summary: L("Transcript ready. Summary missing.")
        default: nil
        }
    }
}

extension TranscriptSegment {
    var hasUnconfirmedTranslation: Bool {
        translationIsProvisional == true || recoveredTranslation != nil
    }
    /// A combined translation is usable as-is. An optional review prompt
    /// must never put a translated paragraph in the automatic retry queue.
    var endingForReview: String? {
        guard let tail = translationTailForReview, hasTranslation, !hasUnconfirmedTranslation,
              text.hasSuffix(tail), text.count > tail.count else { return nil }
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    var needsTranslation: Bool {
        text.contains { !$0.isWhitespace } && (!hasTranslation || translationIsProvisional == true || translationError != nil)
    }
}

extension TranscriptRecord {
    private var interruptedDirect: Bool {
        preservesTranslationRanges == true && source != .file && (status == .failed || status == .interrupted)
    }

    /// Reopening a failed live session must not submit its entire draft or
    /// request a summary of incomplete audio. Offer only genuine omissions.
    func canRetryTranslation(of line: TranscriptSegment) -> Bool {
        line.needsTranslation && (!interruptedDirect || (!line.hasTranslation && !line.hasUnconfirmedTranslation))
    }

    var retryableTextGaps: TextGaps {
        guard interruptedDirect else { return textGaps }
        guard targetLanguage != nil,
              segments.contains(where: canRetryTranslation) else { return [] }
        return .translation
    }

    var retryMessage: String? {
        guard status == .completed || interruptedDirect else { return nil }
        let gaps = retryableTextGaps
        if interruptedDirect, gaps.contains(.translation) { return L("Some lines have no translation.") }
        return gaps.message
    }

    var translationToReview: TranscriptSegment? {
        guard status == .completed || interruptedDirect, targetLanguage != nil else { return nil }
        return segments.last { $0.endingForReview != nil }
    }

    var textGaps: TextGaps {
        guard !segments.isEmpty else { return [] }
        var gaps: TextGaps = []
        if targetLanguage != nil, segments.contains(where: \.needsTranslation) { gaps.insert(.translation) }
        if (summaryRequested == true || error?.context == "Summary failed: "),
           summary?.contains(where: { !$0.isWhitespace }) != true { gaps.insert(.summary) }
        return gaps
    }
}

/// Compact metadata for the export sheet. A selection does not retain a copy of any transcript.
struct ExportNotes: OptionSet {
    let rawValue: Int
    static let translation = ExportNotes(rawValue: 1)
    static let summary = ExportNotes(rawValue: 2)
    static let unconfirmed = ExportNotes(rawValue: 4)
    static let estimated = ExportNotes(rawValue: 8)
    static let reviewEnding = ExportNotes(rawValue: 16)

    init(rawValue: Int) { self.rawValue = rawValue }
    init(_ record: TranscriptRecord) {
        self = []
        let gaps = record.textGaps
        if gaps.contains(.translation), record.segments.contains(where: { $0.needsTranslation && !$0.hasUnconfirmedTranslation }) {
            insert(.translation)
        }
        if gaps.contains(.summary) { insert(.summary) }
        if record.translationToReview != nil { insert(.reviewEnding) }
        if record.segments.contains(where: \.hasUnconfirmedTranslation) { insert(.unconfirmed) }
        if record.segments.contains(where: \.estimated) { insert(.estimated) }
    }
    func message(for format: ExportFormat) -> String? {
        var notes: [String] = []
        let subtitles = format == .subtitles || format == .webVTT
        if contains(.unconfirmed) { notes.append(L("Unconfirmed translations are omitted.")) }
        if contains(.translation) { notes.append(L("Some lines have no translation.")) }
        if contains(.reviewEnding) { notes.append(L("Check whether the translation includes the last sentence.")) }
        if contains(.summary) && !subtitles { notes.append(L("A requested summary is missing.")) }
        if contains(.estimated) && subtitles { notes.append(L("Some subtitle times are estimated.")) }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
