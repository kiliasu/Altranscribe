import Foundation
import NaturalLanguage

/// Project untimed passages onto a subtitle timeline without changing the transcript that was saved or translated.
extension TranscriptExport {
    typealias Cue = (start: Double, end: Double, lines: [String])

    /// A translated cue shows its original first. A missing end allows two seconds, up to the next cue.
    static func cues(_ record: TranscriptRecord) -> [Cue] {
        // A direct translation can span multiple source sentences. Splitting
        // it by display width would invent pairs the provider never supplied.
        let preserveRanges = record.source != .file &&
            (record.preservesTranslationRanges ?? GeminiSpeechModels.liveTranslation.contains(record.speechModel))
        if preserveRanges, record.segments.contains(where: detached) {
            // Independent output observations can overlap speech. Keep them
            // in separate cues on their own clock; neither side can truncate
            // the other's time or be assigned to the neighbouring sentence.
            let speech = record.segments.filter { !detached($0) }
            let replies = record.segments.filter(detached)
            let result = cues(speech, preserveRanges: true) + cues(replies, preserveRanges: true)
            return result.sorted { $0.start < $1.start }
        }
        return cues(record.segments, preserveRanges: preserveRanges)
    }

    private static func detached(_ row: TranscriptSegment) -> Bool {
        row.estimated && row.hasTranslation && !row.text.contains(where: { !$0.isWhitespace })
    }

    private static func cues(_ segments: [TranscriptSegment], preserveRanges: Bool) -> [Cue] {
        var result: [Cue] = []
        var sameInstant: [String] = []
        for (index, segment) in segments.enumerated() {
            let next = index + 1 < segments.count ? segments[index + 1].start : .infinity
            let passage = Passage(source: segment.text, translation: segment.translation ?? "")
            if preserveRanges, segment.estimated, segment.end <= segment.start {
                // During the final drain several packets can share the last
                // measured audio time. Display them in the same observed
                // window instead of fabricating a series of millisecond cues.
                if let last = result.indices.last, result[last].end == segment.start {
                    result[last].lines += passage.lines
                    continue
                }
                if next == segment.start { sameInstant += passage.lines; continue }
            }
            let start = max(result.last?.end ?? 0, segment.start)
            let knownEnd = segment.end > segment.start ? segment.end : segment.start + 2
            // Leave the next line its own time. Both formats have millisecond precision.
            let end = max(start + 0.001, min(knownEnd, next))
            let bilingual = segment.hasTranslation && segment.text.contains { !$0.isWhitespace }
            guard segment.estimated, sameInstant.isEmpty,
                  !(preserveRanges && (bilingual || segment.translationNeedsReview != nil || detached(segment))),
                  passage.width > 64 else {
                let lines = sameInstant + passage.lines
                sameInstant.removeAll()
                if !lines.isEmpty { result.append((start, end, lines)) }
                continue
            }

            let pieces = passage.split(duration: end - start)
            let total = pieces.reduce(0) { $0 + $1.width }
            var used = 0, cursor = start
            for piece in pieces {
                used += piece.width
                let until = used == total ? end : start + (end - start) * Double(used) / Double(total)
                result.append((cursor, until, piece.lines))
                cursor = until
            }
        }
        return result
    }

    private struct Passage {
        var source: String
        var translation: String

        var lines: [String] {
            [source, translation].flatMap { $0.split(whereSeparator: \.isNewline) }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }

        // Rough display width. Treat a whole grapheme as one unit, or two for wide scripts and emoji.
        private func units(_ text: String) -> Int { text.reduce(0) { $0 + ($1.utf8.count >= 3 ? 2 : 1) } }
        var width: Int { max(units(source), units(translation)) }

        func split(duration: Double) -> [Passage] {
            var originals = Self.sentences(source), translations = Self.sentences(translation)
            // Keep matching sentence boundaries. When a translation merges sentences, align the shorter
            // text with the longer one's relative positions, preserving both tails.
            if originals.count != translations.count {
                if units(source) >= units(translation) {
                    translations = Self.parts(translation, weights: originals.map(\.count))
                } else {
                    originals = Self.parts(source, weights: translations.map(\.count))
                }
            }

            // Aim for two short lines and limit very brief flashes in dense passages.
            let rate = Double(width) / max(0.75, duration)
            let minimum = max(1, Int((rate * 0.75).rounded(.up)))
            let limit = max(minimum, min(64, max(32, Int(rate * 7))))
            var pieces: [Passage] = []
            for (original, translated) in zip(originals, translations) {
                let pair = Passage(source: original, translation: translated)
                let count = max(1, (pair.width + limit - 1) / limit)
                let weights = Array(repeating: 1, count: count)
                let parts = Self.parts(original, weights: weights)
                let subtitles = Self.parts(translated, weights: weights)
                for (source, translation) in zip(parts, subtitles) {
                    let part = Passage(source: source, translation: translation)
                    guard !part.lines.isEmpty else { continue }
                    if let last = pieces.last, last.width < minimum || last.width + part.width <= limit {
                        pieces[pieces.count - 1].source += source
                        pieces[pieces.count - 1].translation += translation
                    } else { pieces.append(part) }
                }
            }
            if pieces.count > 1, let last = pieces.last, last.width < minimum {
                let tail = pieces.removeLast()
                pieces[pieces.count - 1].source += tail.source
                pieces[pieces.count - 1].translation += tail.translation
            }
            return pieces
        }

        /// Keep punctuation and spaces between tokenized sentences. A token may omit both.
        private static func sentences(_ text: String) -> [String] {
            guard !text.isEmpty else { return [""] }
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            var cursor = text.startIndex, result: [String] = []
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                result.append(String(text[cursor..<range.upperBound]))
                cursor = range.upperBound
                return true
            }
            if result.isEmpty { return [text] }
            if cursor < text.endIndex { result[result.count - 1] += text[cursor...] }
            return result
        }

        /// Fit long sentences, including speech with no punctuation, without breaking a composed character.
        private static func parts(_ text: String, weights: [Int]) -> [String] {
            guard weights.count > 1 else { return [text] }
            // Don't spread a short reply across several cues one letter at a time.
            guard text.count >= 8 else { return [text] + Array(repeating: "", count: weights.count - 1) }
            let characters = Array(text), total = weights.reduce(0, +)
            let span = characters.count / weights.count
            let margin = max(3, span / 6)
            let radius = max(margin, min(16, span / 2))
            var cursor = 0, used = 0, result: [String] = []
            for weight in weights.dropLast() {
                used += weight
                let target = characters.count * used / total
                var end = cursor, best = Int.max
                for cut in (target - radius)...(target + radius) where cut >= cursor + 4 && cut <= characters.count - 4 {
                    let last = characters[cut - 1]
                    // A little extra room for a word boundary avoids cutting longer words in half.
                    if abs(cut - target) > margin && !last.isWhitespace { continue }
                    let punctuation = "。！？、，；".contains(last) || (".!?,;".contains(last) && characters[cut].isWhitespace)
                    let priority = punctuation ? 0 : last.isWhitespace ? 1 : 2
                    let score = priority * (radius + 1) + abs(cut - target)
                    if score < best { end = cut; best = score }
                }
                result.append(String(characters[cursor..<end]))
                cursor = end
            }
            result.append(String(characters[cursor...]))
            return result
        }
    }
}
