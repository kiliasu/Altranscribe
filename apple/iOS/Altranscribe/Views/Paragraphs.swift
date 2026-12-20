import Foundation
import AltranscribeCore

/// Sentences as a reader takes them in: one paragraph until the speaker pauses, or after a few sentences.
struct Paragraph: Identifiable, Equatable {
    let id: UUID
    let start: Double
    var original: String
    var translation: String?
    /// The newest words of a translated session, whose translation hasn't come yet.
    var awaitingTranslation = false
}

/// One block of a transcript page: a paragraph, or a stretch heard without a connection.
enum TextBlock: Identifiable, Equatable {
    case paragraph(Paragraph)
    case gap(AppModel.GapState)

    var id: String {
        switch self {
        case .paragraph(let paragraph): paragraph.id.uuidString
        case .gap(let gap): "gap-\(gap.start)"
        }
    }
    var start: Double {
        switch self {
        case .paragraph(let paragraph): paragraph.start
        case .gap(let gap): gap.start
        }
    }
}

enum Paragraphs {
    /// A pause this long starts a new paragraph.
    static let pause: Double = 2

    static func make(_ segments: [TranscriptSegment], translated: Bool) -> [Paragraph] {
        let limit = translated ? 3 : 5
        var result: [Paragraph] = []
        var count = 0
        var lastEnd: Double?
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let translation = segment.translation?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            guard !text.isEmpty || translation != nil else { continue }
            let paused = lastEnd.map { segment.start - $0 >= pause } ?? true
            if result.isEmpty || paused || count >= limit {
                result.append(Paragraph(id: segment.id, start: segment.start, original: text, translation: translation))
                count = 1
            } else {
                let last = result.count - 1
                result[last].original = join(result[last].original, text)
                if let translation { result[last].translation = join(result[last].translation ?? "", translation) }
                count += 1
            }
            lastEnd = segment.end
        }
        // Only the newest words can still be waiting for their translation.
        if translated, let last = segments.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           last.translation?.isEmpty ?? true, !result.isEmpty {
            result[result.count - 1].awaitingTranslation = true
        }
        return result
    }

    /// Paragraphs and gaps in the order they were heard.
    static func blocks(_ paragraphs: [Paragraph], gaps: [AppModel.GapState]) -> [TextBlock] {
        (paragraphs.map(TextBlock.paragraph) + gaps.map(TextBlock.gap)).sorted { $0.start < $1.start }
    }

    /// Two runs of text joined as a reader expects: with a space between words, without one between Chinese or
    /// Japanese characters.
    static func join(_ first: String, _ second: String) -> String {
        guard !first.isEmpty else { return second }
        guard !second.isEmpty else { return first }
        if let last = first.last, let next = second.first, isWide(last) || isWide(next) { return first + second }
        return first + " " + second
    }

    private static func isWide(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x3000...0x9FFF).contains(scalar.value) || (0xAC00...0xD7AF).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
