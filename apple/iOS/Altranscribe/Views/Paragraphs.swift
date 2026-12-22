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

    enum ID: Hashable { case paragraph(UUID), gap(Double) }
    var id: ID {
        switch self {
        case .paragraph(let paragraph): .paragraph(paragraph.id)
        case .gap(let gap): .gap(gap.start)
        }
    }
    var paragraphID: UUID? {
        if case .paragraph(let paragraph) = self { return paragraph.id }
        return nil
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
        Cache().paragraphs(segments, translated: translated)
    }

    /// The paragraphs last made for a page, carried on from there: a session that grows by a word at a time has only
    /// its last paragraphs made again, and a page whose lines haven't changed none at all.
    final class Cache {
        private var segments: [TranscriptSegment] = []
        private var translated = false
        private var made: [Paragraph] = []
        /// For each paragraph, the index of its first line and the end of its last.
        private var starts: [Int] = []
        private var ends: [Double] = []
        private var gaps: [AppModel.GapState] = []
        private var cachedBlocks: [TextBlock]?

        func paragraphs(_ segments: [TranscriptSegment], translated: Bool) -> [Paragraph] {
            // Unchanged lines share their storage, so this is a moment's work however long the transcript is.
            if translated == self.translated, segments == self.segments { return made }
            var keep = 0
            if translated == self.translated, !made.isEmpty {
                var first = 0
                let shared = min(self.segments.count, segments.count)
                while first < shared && self.segments[first] == segments[first] { first += 1 }
                // From the paragraph before the one that holds the first changed line, which that line may now join.
                if let holding = starts.lastIndex(where: { $0 <= first }) { keep = max(0, holding - 1) }
            }
            let limit = translated ? 3 : 5
            var result = Array(made.prefix(keep)), resultStarts = Array(starts.prefix(keep)), resultEnds = Array(ends.prefix(keep))
            var count = 0
            var lastEnd = resultEnds.last
            // Whether the paragraph is of lines said in the target language already, which are shown once. Such lines
            // stand by themselves: with others they would be missing where only translations or originals show.
            var once = false
            // The first line kept from before began a paragraph, and still does.
            var startsOne = keep > 0
            for index in (keep > 0 ? starts[keep] : 0)..<segments.count {
                let segment = segments[index]
                let shown = segment.shown
                let text = shown.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let translation = shown.translation?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                guard !text.isEmpty || translation != nil else { continue }
                // A translation that came without the words it belongs to goes on with what is being read: it is no
                // sentence of its own, and the time it came at is no pause in the speech.
                if text.isEmpty, let translation, !startsOne, !result.isEmpty {
                    result[result.count - 1].translation = join(result[result.count - 1].translation ?? "", translation)
                    continue
                }
                let paused = lastEnd.map { segment.start - $0 >= pause } ?? true
                if startsOne || result.isEmpty || paused || count >= limit || once != segment.repeatsItself {
                    startsOne = false
                    once = segment.repeatsItself
                    result.append(Paragraph(id: segment.id, start: segment.start, original: text, translation: translation))
                    resultStarts.append(index)
                    resultEnds.append(segment.end)
                    count = 1
                } else {
                    let last = result.count - 1
                    result[last].original = join(result[last].original, text)
                    if let translation { result[last].translation = join(result[last].translation ?? "", translation) }
                    resultEnds[last] = segment.end
                    count += 1
                }
                lastEnd = segment.end
            }
            // Words and a translation that came in lines of their own can say the same too.
            for index in keep..<result.count {
                if let translation = result[index].translation, let one = TranscriptSegment.once(result[index].original, translation) {
                    result[index].original = one
                    result[index].translation = nil
                }
            }
            // Only the newest words can still be waiting for their translation, and not once it has failed.
            if translated, let last = segments.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
               last.translation?.isEmpty ?? true, last.translationError == nil, !result.isEmpty {
                result[result.count - 1].awaitingTranslation = true
            }
            self.segments = segments; self.translated = translated
            made = result; starts = resultStarts; ends = resultEnds
            cachedBlocks = nil
            return result
        }

        /// The paragraphs with the page's gaps among them, in the order they were heard.
        func blocks(_ segments: [TranscriptSegment], translated: Bool, gaps: [AppModel.GapState]) -> [TextBlock] {
            let paragraphs = self.paragraphs(segments, translated: translated)
            if let cachedBlocks, gaps == self.gaps { return cachedBlocks }
            let blocks = Paragraphs.blocks(paragraphs, gaps: gaps)
            self.gaps = gaps; cachedBlocks = blocks
            return blocks
        }
    }

    /// Paragraphs and gaps in the order they were heard.
    static func blocks(_ paragraphs: [Paragraph], gaps: [AppModel.GapState]) -> [TextBlock] {
        // The paragraphs follow their lines, which are in the order heard already.
        guard !gaps.isEmpty else { return paragraphs.map(TextBlock.paragraph) }
        return (paragraphs.map(TextBlock.paragraph) + gaps.map(TextBlock.gap)).sorted { $0.start < $1.start }
    }

    /// Two runs of text joined as a reader expects: with a space between words — Korean included — and without one
    /// between Chinese or Japanese characters.
    static func join(_ first: String, _ second: String) -> String {
        guard !first.isEmpty else { return second }
        guard !second.isEmpty else { return first }
        if let last = first.last, let next = second.first, isWide(last) || isWide(next) { return first + second }
        return first + " " + second
    }

    private static func isWide(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x3000...0x9FFF).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
