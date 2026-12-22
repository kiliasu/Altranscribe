import Foundation
import NaturalLanguage

/// Turns a passage and the times of its words into one line for each sentence.
public enum TimedText {
    struct Word { let text: String, start: Double, end: Double }

    /// `words` may leave some of the passage out, such as punctuation, and what cannot be found in it is
    /// skipped. A sentence without a timed word, or a passage with no times at all, gets its share of
    /// `range` by length and is marked as estimated.
    /// With `loudness`, a line that runs into a clear silence after its last word ends at that word's last sound.
    static func lines(of passage: String, words: [Word], range: ClosedRange<Double>, loudness: Loudness? = nil) -> [TranscriptSegment] {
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
            var end = max(start, min(range.upperBound, inside.last?.end ?? share(sentence.upperBound)))
            if let loudness, let last = inside.last { end = loudness.end(of: (start, end), lastWordStart: last.start) }
            lines.append(TranscriptSegment(start: start, end: end,
                text: passage[sentence].trimmingCharacters(in: .whitespacesAndNewlines), estimated: inside.isEmpty))
        }
        return lines
    }

    /// A passage heard without word times, one line for each sentence, each given its share of `range` by length.
    public static func sentences(of passage: String, range: ClosedRange<Double>) -> [TranscriptSegment] {
        lines(of: passage, words: [], range: range)
    }
}

/// Where a passage is loud enough to be speech, every 10 milliseconds. The aligner can stretch a sentence's
/// last word over the silence after it when the next word is one it cannot place, such as a number the
/// model wrote in digits, and the line then ends seconds after its last word was spoken.
struct Loudness {
    static let frame = 160
    /// Silence shorter than this after a line's last word is a pause inside speech, and is left alone.
    static let pause = 60
    /// Sound at the very end of a line that may be the next sentence's first sound, let in with the silence.
    static let onset = 30
    /// What is kept after the last loud frame, for the fall of the last sound.
    static let tail = 0.12
    private let levels: [Float]
    private let start: Double
    private let threshold: Float?

    init(_ audio: AudioChunk) {
        start = audio.start
        levels = stride(from: 0, to: audio.samples.count, by: Self.frame).map { from in
            let frame = audio.samples[from ..< min(audio.samples.count, from + Self.frame)]
            return (frame.reduce(Float.zero) { $0 + $1 * $1 } / Float(frame.count)).squareRoot()
        }
        let sorted = levels.sorted()
        guard sorted.count >= 50 else { threshold = nil; return }
        let quiet = sorted[sorted.count / 10], loud = sorted[sorted.count * 95 / 100]
        // Without a clear difference between speech and the rest, such as under music, nothing is trimmed.
        threshold = loud > max(quiet * 4, 0.003) ? quiet + 0.1 * (loud - quiet) : nil
    }

    /// Where a line ends: at its last word's last sound when a clear silence follows it inside the line,
    /// and otherwise where the aligner put it.
    func end(of line: (start: Double, end: Double), lastWordStart: Double) -> Double {
        guard let threshold else { return line.end }
        let first = max(0, Int(((lastWordStart - start) * 100).rounded(.down)))
        let last = min(levels.count, Int(((line.end - start) * 100).rounded(.up)))
        guard first < last else { return line.end }
        var index = last - 1
        while index >= first, last - 1 - index < Self.onset, levels[index] >= threshold { index -= 1 }
        let silenceEnd = index
        while index >= first, levels[index] < threshold { index -= 1 }
        // The last word has to be heard before the silence: one that only begins after it keeps its line.
        guard index >= first, silenceEnd - index >= Self.pause else { return line.end }
        return min(line.end, max(line.start, start + Double(index + 1) / 100 + Self.tail))
    }
}
