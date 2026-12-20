import Foundation

/// Gemini emits two independently ordered transcripts. Keep the observations
/// until a boundary is supported on *both* sides. A generation end can speed
/// up a drain, but never consumes a source phrase.
struct DirectSpeechCadence {
    private struct Phrase {
        var id = UUID()
        var text: String
        let firstPacket: Int
        var lastPacket: Int
        var end: Double
        var observed: Double
        var question: Bool { text.contains { "?？؟".contains($0) } }
    }

    private struct Track {
        var closed: [Phrase] = []
        var draft: Phrase?
        var last: Phrase? { draft ?? closed.last }
        var count: Int { closed.count + (draft == nil ? 0 : 1) }

        func suffix(from index: Int) -> ArraySlice<Phrase> {
            var result = closed.dropFirst(index)
            if let draft { result.append(draft) }
            return result
        }
        var isEmpty: Bool { draft == nil && closed.isEmpty }

        mutating func close() {
            if let draft { closed.append(draft); self.draft = nil }
        }

        /// Several sentences in one packet have only one observed time.
        /// A fragment following a stop can already belong to another phrase.
        mutating func append(_ text: String, packet: Int, end: Double, observed: Double) {
            var delta = text[...]
            if let value = draft?.text, value.last == ".", value.dropLast().last?.isNumber == true,
               let next = delta.first, !next.isNumber {
                // The dot ended the previous sentence, not a decimal.
                close()
            }
            if draft == nil, !closed.isEmpty {
                let marks = delta.prefix { ".。!！?？…؟।’”\"'」』）)]".contains($0) }
                if !marks.isEmpty { closed[closed.count - 1].text += marks }
                delta = delta.dropFirst(marks.count)
            }
            guard !delta.isEmpty else { return }
            if !delta.contains(where: CloudSpeechState.isWord), draft == nil {
                if !closed.isEmpty { closed[closed.count - 1].text += delta }
                return
            }
            var phrase = draft ?? Phrase(text: "", firstPacket: packet, lastPacket: packet, end: end, observed: observed)
            phrase.text += delta
            if delta.contains(where: CloudSpeechState.isWord) { phrase.lastPacket = packet }
            phrase.end = end
            phrase.observed = observed
            draft = phrase
            guard delta.contains(where: { ".。!！?？…؟।".contains($0) }) else { return }
            var rest = phrase.text[...]
            while let stop = CloudSpeechState.sentenceEnd(in: rest) { rest = rest[stop...] }
            guard rest.startIndex != phrase.text.startIndex else { return }
            if rest.contains(where: CloudSpeechState.isWord) {
                let suffix = String(rest)
                phrase.text = String(phrase.text[..<rest.startIndex])
                closed.append(phrase)
                draft = Phrase(text: suffix, firstPacket: packet, lastPacket: packet, end: end, observed: observed)
            } else {
                close()
            }
        }
    }

    private var source = Track(), reply = Track()
    private var packet = 0
    private var delays: [Double] = []
    private var start: Double?
    private var sendsGenerationEnd = false
    private(set) var outputEnded = false
    private(set) var settled = false
    private var hasPair = false

    /// All changed rows in a revision are saved together, including a
    /// previously separate stretch on which both clocks now agree.
    struct Revision {
        var rewound = 0
        var unchanged = 0
        var committed: [TranscriptSegment] = []
        var pending: [TranscriptSegment] = []
        var publishLast = false
    }

    private var delay: Double? { delays.isEmpty ? nil : delays.sorted()[delays.count / 2] }

    /// A fragment spanning two inputs could be a combined translation.
    /// Only text begun after the last translated words is a retryable gap.
    private var unansweredFrom: Int? {
        guard let input = source.last else { return nil }
        guard let output = reply.last else { return 0 }
        guard input.firstPacket > output.lastPacket, let first = source.closed.first,
              first.firstPacket <= output.lastPacket else { return nil }
        return source.count - source.closed.reversed().prefix { $0.firstPacket > output.lastPacket }.count
            - (source.draft == nil ? 0 : 1)
    }

    var pairAvailable: Bool {
        if settled { return hasPair }
        return !source.isEmpty && !reply.isEmpty && unansweredFrom == nil
    }

    var acknowledged: Bool {
        guard outputEnded, pairAvailable, source.count == 1, reply.count == 1,
              let input = source.last, let target = reply.last else { return false }
        return CloudSpeechState.sentences(in: input.text).count == CloudSpeechState.sentences(in: target.text).count
    }

    var terminal: Bool {
        acknowledged && (settled || (source.draft == nil && reply.draft == nil))
    }

    mutating func receive(input: String?, output: String?, at end: Double, from origin: Double, observed: Double,
                          resumed: Bool, paused: Bool, generated: Bool, turnEnded: Bool,
                          canAcknowledge: Bool) -> Revision? {
        guard !settled else { return nil }
        // Once generation ends are available, turnComplete (including
        // delayed duplicates) is only the second half of that signal.
        if generated { sendsGenerationEnd = true }
        let ended = generated || (turnEnded && !sendsGenerationEnd)
        let hasInput = input?.contains(where: CloudSpeechState.isWord) == true
        let hasOutput = output?.contains(where: CloudSpeechState.isWord) == true
        let changed = input?.isEmpty == false || output?.isEmpty == false
        guard changed || (ended && canAcknowledge && !outputEnded && !reply.isEmpty) else { return nil }
        packet += 1
        if start == nil { start = origin }
        if hasInput, !source.closed.isEmpty, source.draft == nil, let fragment = reply.draft,
           !CloudSpeechState.pendingNumber(in: fragment.text), (paused && resumed) || (outputEnded && hasOutput) {
            reply.close()
        }
        if hasOutput { outputEnded = false }
        if let input { source.append(input, packet: packet, end: end, observed: observed) }
        if let output { reply.append(output, packet: packet, end: end, observed: observed) }
        if ended, canAcknowledge, !reply.isEmpty { outputEnded = true }
        return revision(finishing: false)
    }

    mutating func finish() -> Revision? {
        guard !settled else { return nil }
        hasPair = pairAvailable
        let result = revision(finishing: true)
        settled = true
        return result
    }

    /// Match *intervals* observed in each track. For example, both
    /// (AB → a, C → b) and (A → a, B → b) can have a perfectly regular
    /// cadence. Do not choose the former just because B was already spoken.
    private struct Cut {
        let inputs: Int
        let outputs: Int
        let lag: Double
        var review = false
    }

    private static let clockJitter = 0.21 // two 100 ms frames, allowing for rounding

    /// Both clocks must advance independently. A network slowdown can
    /// be exactly one sentence long, even with a stable previous delay.
    private struct Rhythm {
        let lag: Double
        let spread: Double
        let count: Int
        let tolerance: Double
        let contrasted: Bool

        init?(_ inputs: ArraySlice<Phrase>, _ outputs: ArraySlice<Phrase>) {
            var lags: [Double] = []
            var spacing = Double.infinity
            var questions = Set<Bool>()
            var agrees = true
            var previous: (Double, Double)?
            // Keep a bounded sample at each end. A change of pace can
            // resolve the ambiguity of an arbitrarily long uniform opening.
            let n = min(inputs.count, outputs.count)
            for index in 0..<min(8, n) {
                let offset = index < 4 ? index : max(0, n - 8) + index
                let input = inputs[inputs.startIndex + offset], output = outputs[outputs.startIndex + offset]
                guard input.lastPacket <= output.lastPacket else { break }
                if let (s, t) = previous {
                    guard input.observed > s, output.observed > t else { break }
                    spacing = min(spacing, input.observed - s, output.observed - t)
                }
                lags.append(output.observed - input.observed)
                previous = (input.observed, output.observed)
                // The first response might cover more than one input.
                // Only compare punctuation in the following exchanges.
                if index > 0 {
                    questions.insert(input.question)
                    agrees = agrees && input.question == output.question
                }
            }
            guard lags.count >= 2 else { return nil }
            // The audio clock advances in 100 ms steps. Allow two frames
            // of jitter, with more room for widely spaced observations.
            let tolerance = max(DirectSpeechCadence.clockJitter, min(0.6, spacing / 3))
            let center = lags.sorted()[lags.count / 2]
            let deviations = lags.map { abs($0 - center) }
            // A single slow reply must not eliminate the correct phase
            // while a shifted interpretation happens to look regular.
            let matches = deviations.filter { $0 <= tolerance }.count
            guard matches == lags.count || (lags.count >= 3 && matches == lags.count - 1) else { return nil }
            self.tolerance = tolerance
            contrasted = lags.count >= 4 && agrees && questions.count > 1
            lag = center
            // Discard the worst deviation in the ranking as well as
            // the admission check. One slow packet cannot nominate a
            // different neighbour simply by moving the average.
            let typical = deviations.sorted().dropLast()
            spread = typical.reduce(0, +) / Double(typical.count)
            count = lags.count
        }
    }

    private func nextCut() -> Cut? {
        let a = source.closed, b = reply.closed
        guard let first = a.first, let response = b.first,
              let next = a.dropFirst().first ?? source.draft,
              let following = b.dropFirst().first ?? reply.draft else { return nil }
        if first.firstPacket <= response.firstPacket, response.lastPacket < next.firstPacket,
           next.firstPacket <= following.firstPacket, next.end > first.end {
            return Cut(inputs: 1, outputs: 1, lag: response.observed - first.observed)
        }
        guard a.count >= 2, b.count >= 2 else { return nil }

        // Two exchanges with no overlap. Multiple output phrases before
        // the next exchange belong together. An output can precede its
        // input transcription; require a subsequent exchange to agree.
        let j = max(0, b.prefix { $0.lastPacket < a[1].firstPacket }.count - 1)
        guard j + 1 < b.count else { return nil }
        let between = b[j].lastPacket < a[1].firstPacket && a[1].lastPacket <= b[j + 1].firstPacket
        if between && a[0].lastPacket <= b[0].firstPacket {
            return Cut(inputs: 1, outputs: j + 1, lag: b[j].observed - a[0].observed)
        }

        // FIFO and an opening merge are competing explanations. A late
        // catch-up can rule out an offset, even after many identical beats.
        let caughtUp = b[b.count - 2].observed >= a.last!.observed && b.last!.observed > b[b.count - 2].observed
        let contested = a[1].lastPacket <= b[j].lastPacket
        var candidates: [(cut: Cut, rhythm: Rhythm)] = []
        for i in 0..<min(6, a.count - 1) {
            guard a[i].lastPacket <= b[j].lastPacket else { break }
            if i + b.count - j > a.count && caughtUp { continue }
            guard let rhythm = Rhythm(a.dropFirst(i), b.dropFirst(j)) else { continue }
            candidates.append((Cut(inputs: i + 1, outputs: j + 1, lag: rhythm.lag), rhythm))
        }
        if candidates.count == 1, let only = candidates.first {
            // An overlapping opening needs at least three *following*
            // observations, or a distinct catch-up on the output side.
            if !contested || only.rhythm.count >= 4 || (caughtUp && only.cut.inputs == 1) {
                return only.cut
            }
        } else if candidates.count > 1 {
            // If the source intervals vary, the delay that tracks those
            // changes can resolve the phase. A uniform rhythm cannot.
            let best = candidates.sorted { $0.rhythm.spread < $1.rhythm.spread }
            if best[0].rhythm.count >= 4, best[0].rhythm.spread + 0.1 < best[1].rhythm.spread,
               best[0].rhythm.spread < best[0].rhythm.tolerance / 2 {
                return best[0].cut
            }
            // When timings are indistinguishable, a repeated alternation
            // of questions and answers can also discriminate the phases.
            let contrasted = candidates.filter(\.rhythm.contrasted)
            if contrasted.count == 1 { return contrasted[0].cut }
        }
        return resynchronize(contested: contested)
    }

    /// A fragment, a split reply or output-first transcription can defeat
    /// the first comparison forever. Find a fresh run, independently of
    /// the unresolved prefix. Keep the preceding exchange intact.
    private func resynchronize(contested: Bool) -> Cut? {
        let a = source.closed, b = reply.closed
        guard a.count >= 3, b.count >= 3 else { return nil }
        for i in max(1, a.count - 6)..<(a.count - 1) {
            let matches = (max(1, b.count - 6)..<(b.count - 1)).compactMap { j -> Cut? in
                guard let rhythm = Rhythm(a.dropFirst(i), b.dropFirst(j)) else { return nil }
                let separate = b[j - 1].lastPacket < a[i].firstPacket &&
                    b[j].lastPacket < a[i + 1].firstPacket && a[i + 1].lastPacket <= b[j + 1].firstPacket
                let recurring = delay.map { abs(rhythm.lag - $0) <= rhythm.tolerance } == true
                if contested {
                    // A regular train of late replies also fits every
                    // apparent pause. Wait for a change in both clocks.
                    guard rhythm.count >= 3, separate || recurring,
                          abs(a[i].observed - a[i - 1].observed - (b[j].observed - b[j - 1].observed)) <= rhythm.tolerance,
                          abs(a[i].observed - a[i - 1].observed - (a[i + 1].observed - a[i].observed)) > rhythm.tolerance else { return nil }
                } else if !separate && !(recurring && rhythm.count >= 3) { return nil }
                return Cut(inputs: i, outputs: j, lag: rhythm.lag, review: i > 1 || j > 1)
            }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    // A split can become apparent only after a newer input has arrived.
    // Keep two adjacent exchanges reversible instead of leaving the excess
    // reply on the newest sentence. Never fold an entire recording back.
    private var recent: [TranscriptSegment] = []
    private mutating func regroup(_ row: TranscriptSegment, outputs: ArraySlice<Phrase>,
                                  in revision: inout Revision) -> TranscriptSegment {
        // Multiple fragments in the same measured response window are
        // a local split. They do not contradict earlier exchanges.
        if let delay, let first = outputs.first, let last = outputs.last,
           abs(first.observed - row.end - delay) <= Self.clockJitter,
           last.observed - first.observed <= Self.clockJitter {
            return row
        }
        var group = recent.first ?? row
        let range = recent + [row]
        group.text = range.map(\.text).joined()
        group.translation = range.compactMap(\.translation).joined()
        group.end = row.end
        group.translationNeedsReview = true
        let local = min(revision.committed.count, recent.count)
        revision.committed.removeLast(local)
        revision.rewound += recent.count - local
        recent.removeAll()
        return group
    }

    private mutating func revision(finishing: Bool) -> Revision {
        var result = Revision()
        while let cut = nextCut() {
            let a = source.closed.prefix(cut.inputs), b = reply.closed.prefix(cut.outputs)
            if max(cut.inputs, cut.outputs) > 4 {
                // A late anchor need not imply any pairing in the old,
                // ambiguous prefix. Preserve its separate observations.
                preview = Preview()
                result.committed += independentRows(a, b, from: start ?? 0, gap: nil, frontier: 0)
                recent.removeAll()
            } else {
                var row = span(a, b, from: start ?? 0, review: cut.review)
                if cut.outputs > 1, cut.inputs == 1 { row = regroup(row, outputs: b, in: &result) }
                if row.translationNeedsReview == true {
                    recent.removeAll()
                } else {
                    recent.append(row)
                    if recent.count > 2 { recent.removeFirst() }
                }
                result.committed.append(row)
            }
            start = result.committed.last?.end
            if cut.lag > 0 {
                delays.append(cut.lag)
                if delays.count > 7 { delays.removeFirst() }
            }
            source.closed.removeFirst(cut.inputs)
            reply.closed.removeFirst(cut.outputs)
        }

        let from = start ?? 0
        let gap = unansweredFrom
        let separate = max(source.count, reply.count) > 4
        if separate || reply.isEmpty && source.count > 1 {
            // Both clocks can fit for many identical beats. Publish the
            // tracks independently until evidence discriminates. Only the
            // small mutable suffix is redrawn for each packet.
            if !result.committed.isEmpty || finishing { preview = Preview() }
            result.unchanged = preview.left + preview.right
            let frontier = min(source.closed.last?.lastPacket ?? 0, reply.closed.last?.lastPacket ?? 0)
            result.pending = independentRows(source.suffix(from: preview.left), reply.suffix(from: preview.right),
                                             from: preview.end ?? from, gap: gap, frontier: frontier)
        } else {
            preview = Preview()
            let a = source.suffix(from: 0), b = reply.suffix(from: 0)
            guard !a.isEmpty || !b.isEmpty else { return result }
            if let gap, gap > 0, finishing || (gap == 1 && b.count == 1 && reply.draft == nil) {
                let prefix = span(a.prefix(gap), b, from: from, review: gap > 1 || b.count > 1)
                result.pending = [prefix, span(a.dropFirst(gap), [], from: prefix.end)]
            } else if finishing && a.count == 1 && b.count > 1 {
                result.pending = [regroup(span(a, b, from: from), outputs: b, in: &result)]
            } else {
                let uncertain = !b.isEmpty && (a.count > 1 || b.count > 1 || a.isEmpty ||
                    CloudSpeechState.sentences(in: a[0].text).count != CloudSpeechState.sentences(in: b[0].text).count)
                result.pending = [span(a, b, from: from, review: uncertain)]
            }
        }
        result.publishLast = finishing || terminal
        return result
    }

    private struct Preview {
        var left = 0, right = 0
        var end: Double?
    }
    private var preview = Preview()

    private mutating func independentRows(_ inputs: ArraySlice<Phrase>, _ outputs: ArraySlice<Phrase>,
                                          from: Double, gap: Int?, frontier: Int) -> [TranscriptSegment] {
        var rows: [TranscriptSegment] = []
        var time = from
        var left = inputs, right = outputs
        // Closing marks can still be appended to the last item of each track.
        while !left.isEmpty || !right.isEmpty {
            let row: TranscriptSegment
            if let input = left.first, right.first.map({ input.lastPacket <= $0.lastPacket }) ?? true {
                let unpaired = !reply.isEmpty && left.startIndex < (gap ?? source.count)
                row = span(left.prefix(1), [], from: time, review: unpaired)
                left = left.dropFirst()
                if input.lastPacket < frontier { preview.left += 1; preview.end = row.end }
            } else if let output = right.first {
                row = span([], right.prefix(1), from: time, review: true)
                right = right.dropFirst()
                if output.lastPacket < frontier { preview.right += 1; preview.end = row.end }
            } else { break }
            rows.append(row)
            time = row.end
        }
        return rows
    }

    private func span(_ a: ArraySlice<Phrase>, _ b: ArraySlice<Phrase>, from: Double, review: Bool = false) -> TranscriptSegment {
        let first = [a.first, b.first].compactMap { $0 }.min { $0.firstPacket < $1.firstPacket }!
        var row = TranscriptSegment(start: from, end: max(from, a.last?.end ?? b.last!.end),
                                    text: a.map(\.text).joined(), estimated: true)
        row.id = first.id
        if !b.isEmpty { row.translation = b.map(\.text).joined() }
        if review { row.translationNeedsReview = true }
        return row
    }
}
