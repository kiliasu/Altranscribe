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
    /// Earlier builds inferred a missing last sentence from punctuation.
    /// Keep that uncertainty visible without appending to an existing translation.
    var needsAlignmentReview: Bool {
        translationNeedsReview == true || (translationTailForReview != nil && hasTranslation)
    }
    /// An independent output may already cover these words.
    /// Only an explicit request for unpaired lines can translate them.
    var canTranslateUnpaired: Bool {
        translationNeedsReview != nil && !hasTranslation && !hasUnconfirmedTranslation &&
            text.contains { !$0.isWhitespace }
    }
    var needsTranslation: Bool {
        !needsAlignmentReview && !canTranslateUnpaired && text.contains { !$0.isWhitespace } &&
            (!hasTranslation || translationIsProvisional == true || translationError != nil)
    }
}

extension TranscriptRecord {
    private var interruptedDirect: Bool {
        preservesTranslationRanges == true && source != .file && (status == .failed || status == .interrupted)
    }

    /// Reopening a failed live session must not submit its entire draft or
    /// request a summary of incomplete audio. Offer only genuine omissions.
    func canRetryTranslation(of line: TranscriptSegment) -> Bool {
        guard line.needsTranslation else { return false }
        if preservesTranslationRanges == true, source != .file {
            return !line.hasTranslation && !line.hasUnconfirmedTranslation
        }
        return true
    }

    var retryableTextGaps: TextGaps {
        if replacementLanguage != nil {
            return status == .completed ? textGaps.union(.translation) : .translation
        }
        guard interruptedDirect else { return textGaps }
        guard targetLanguage != nil,
              segments.contains(where: canRetryTranslation) else { return [] }
        return .translation
    }

    var retryMessage: String? {
        if let language = replacementLanguage {
            let name = InterfaceLanguage.current.locale.localizedString(forLanguageCode: language) ?? language
            let source = segments.filter { $0.text.contains { !$0.isWhitespace } }
            let ready = source.count { $0.replacementTranslation != nil }
            return L("Translated %@ of %@ into %@.", String(ready), String(source.count), name)
        }
        guard status == .completed || interruptedDirect else { return nil }
        let gaps = retryableTextGaps
        if interruptedDirect, gaps.contains(.translation) { return L("Some lines have no translation.") }
        return gaps.message
    }

    var needsAlignmentReview: Bool {
        (status == .completed || interruptedDirect) && targetLanguage != nil &&
            segments.contains(where: \.needsAlignmentReview)
    }

    /// An explicit translation can identify an already received reply.
    /// Restrict matching to this unresolved stretch of the original snapshot:
    /// a concurrent fill may remove a row, but cannot change another match.
    func existingReply(for line: Int, translatedAs text: String) -> UUID? {
        guard segments[line].canTranslateUnpaired, source != .file else { return nil }
        func independent(_ row: TranscriptSegment) -> Bool {
            !row.text.contains { !$0.isWhitespace } && row.hasTranslation &&
                !row.hasUnconfirmedTranslation && row.replacementTranslation == nil
        }
        func unresolved(_ row: TranscriptSegment) -> Bool { row.canTranslateUnpaired || independent(row) }
        func normalized(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        var lower = line, upper = line + 1
        while lower > 0, unresolved(segments[lower - 1]) { lower -= 1 }
        while upper < segments.count, unresolved(segments[upper]) { upper += 1 }

        let input = normalized(segments[line].text), output = normalized(text)
        var match: UUID?
        for i in lower..<upper where i != line {
            let row = segments[i]
            // Repeated questions or repeated answers are not unique evidence.
            if normalized(row.text) == input { return nil }
            guard independent(row), let reply = row.translation, normalized(reply) == output else { continue }
            guard match == nil else { return nil }
            match = row.id
        }
        return match
    }

    mutating func publishReplacement() {
        guard let replacementLanguage else { return }
        for i in segments.indices {
            if let text = segments[i].replacementTranslation {
                segments[i].translation = text
                segments[i].replacementTranslation = nil
                segments[i].translationNeedsReview = nil
                segments[i].translationTailForReview = nil
                segments[i].translationError = nil
                segments[i].recoveredTranslation = nil
            } else if segments[i].hasTranslation {
                // Output without a source cannot be translated again.
                segments[i].recoveredTranslation = segments[i].translation
                segments[i].translation = nil
            }
            segments[i].translationIsProvisional = nil
            segments[i].translationSource = nil
        }
        targetLanguage = replacementLanguage
        self.replacementLanguage = nil
        clearResolvedTranslationWarning()
    }

    mutating func clearResolvedTranslationWarning() {
        guard status == .completed, preservesTranslationRanges == true,
              error == CloudSpeechSession.missingTranslation.message,
              !textGaps.contains(.translation) else { return }
        error = nil
    }

    var textGaps: TextGaps {
        guard !segments.isEmpty else { return [] }
        var gaps: TextGaps = []
        if targetLanguage != nil, segments.contains(where: canRetryTranslation) { gaps.insert(.translation) }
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
    static let alignment = ExportNotes(rawValue: 16)

    init(rawValue: Int) { self.rawValue = rawValue }
    init(_ record: TranscriptRecord) {
        self = []
        let gaps = record.textGaps
        if gaps.contains(.translation), record.segments.contains(where: { $0.needsTranslation && !$0.hasUnconfirmedTranslation }) {
            insert(.translation)
        }
        if gaps.contains(.summary) { insert(.summary) }
        if record.needsAlignmentReview { insert(.alignment) }
        if record.segments.contains(where: \.hasUnconfirmedTranslation) { insert(.unconfirmed) }
        if record.segments.contains(where: \.estimated) { insert(.estimated) }
    }
    func message(for format: ExportFormat) -> String? {
        var notes: [String] = []
        let subtitles = format == .subtitles || format == .webVTT
        if contains(.unconfirmed) { notes.append(L("Unconfirmed translations are omitted.")) }
        if contains(.translation) { notes.append(L("Some lines have no translation.")) }
        if contains(.alignment) { notes.append(L("Check translation alignment.")) }
        if contains(.summary) && !subtitles { notes.append(L("A requested summary is missing.")) }
        if contains(.estimated) && subtitles { notes.append(L("Some subtitle times are estimated.")) }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
