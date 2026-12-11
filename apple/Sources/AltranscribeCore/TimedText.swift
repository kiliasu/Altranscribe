import Foundation
import NaturalLanguage

/// Turns a passage and the times of its words into one line for each sentence.
enum TimedText {
    struct Word { let text: String, start: Double, end: Double }

    /// `words` may leave some of the passage out, such as punctuation, and what cannot be found in it is
    /// skipped. A sentence without a timed word, or a passage with no times at all, gets its share of
    /// `range` by length and is marked as estimated.
    static func lines(of passage: String, words: [Word], range: ClosedRange<Double>) -> [TranscriptSegment] {
        var sentences: [Range<String.Index>] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = passage
        tokenizer.enumerateTokens(in: passage.startIndex..<passage.endIndex) { found, _ in
            // Noise without speech can come back as a lone full stop. A line needs a letter or a digit to be one.
            if passage[found].contains(where: { $0.isLetter || $0.isNumber }) { sentences.append(found) }
            return true
        }
        var timed: [(at: String.Index, word: Word)] = []
        var cursor = passage.startIndex
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let found = passage.range(of: text, range: cursor..<passage.endIndex) else { continue }
            timed.append((found.lowerBound, word)); cursor = found.upperBound
        }
        let length = Double(max(1, passage.count)), span = range.upperBound - range.lowerBound
        func share(_ index: String.Index) -> Double {
            range.lowerBound + span * Double(passage.distance(from: passage.startIndex, to: index)) / length
        }
        var lines: [TranscriptSegment] = []
        for sentence in sentences {
            let inside = timed.filter { sentence.contains($0.at) }.map(\.word)
            let earliest = lines.last?.end ?? range.lowerBound
            let start = max(earliest, min(range.upperBound, inside.first?.start ?? share(sentence.lowerBound)))
            let end = max(start, min(range.upperBound, inside.last?.end ?? share(sentence.upperBound)))
            lines.append(TranscriptSegment(start: start, end: end,
                text: passage[sentence].trimmingCharacters(in: .whitespacesAndNewlines), estimated: inside.isEmpty))
        }
        return lines
    }
}
