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
        var numbers = ""
        var names: Set<String> = []

        /// Names and product codes sometimes survive a language change
        /// verbatim. Only a repeated *sequence* of distinct shared tokens
        /// can anchor the two tracks, never a single name or sentence count.
        mutating func collectAnchors() {
            // In some languages ordinary prose contains numeric letters
            // (e.g. 一 in 一起). Only compare explicit ASCII digits.
            numbers = text.split { !$0.isASCII || !$0.isNumber }.joined(separator: " ")
            let words = text.split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
            names = Set(words.filter { word in
                word.count >= 3 && word.contains(where: { $0.isUppercase }) &&
                (word.dropFirst().contains(where: { $0.isUppercase }) || word.contains(where: { $0.isNumber }))
            }.map(String.init))
        }

        func agrees(with other: Phrase) -> Bool {
            question == other.question && (numbers.isEmpty || other.numbers.isEmpty || numbers == other.numbers)
        }

        // A single packet can contain several complete sentences with one
        // timestamp. A mismatch stays visible after the next exchange, even
        // when the two packets themselves form a well-delimited range.
        func compatibleRange(with other: Phrase) -> Bool {
            agrees(with: other) &&
                CloudSpeechState.sentences(in: text).count == CloudSpeechState.sentences(in: other.text).count
        }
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

        private mutating func seal(_ phrase: Phrase) {
            var phrase = phrase
            phrase.collectAnchors()
            closed.append(phrase)
        }

        mutating func close() {
            if let draft { seal(draft); self.draft = nil }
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
                seal(phrase)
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
        return input.compatibleRange(with: target)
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
           !CloudSpeechState.pendingNumber(in: fragment.text), paused && resumed {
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

    /// A reply that regularly arrives after the following phrase can look
    /// just like a merge. Use elapsed times for progress and local splits.
    private struct Cut {
        let inputs: Int
        let outputs: Int
        let lag: Double
        var review = false
        var followingPairs = 0
    }

    private static let clockJitter = 0.21 // two 100 ms frames, allowing for rounding

    /// A sequence of turns can locate a boundary on *both* tracks. Neither
    /// an isolated question mark nor a repeated number is a unique marker.
    /// Keep the disputed prefix together. If a later run establishes more
    /// than one possible offset, leave the two timelines independent.
    private func supportedBoundary() -> Cut? {
        let a = source.closed, b = reply.closed
        guard a.count >= 4, b.count >= 4 else { return nil }
        // Compare a few complete exchanges on each side of the open span.
        // Work per packet stays bounded even if an ambiguous run is long.
        func boundaries(_ count: Int) -> [Int] {
            let last = count - 3
            return Array(1...min(4, last)) + (last > 4 ? Array(max(5, last - 3)...last) : [])
        }
        let inputs = boundaries(a.count), outputs = boundaries(b.count)
        let surplus = a.count - b.count
        let offsets = min(0, surplus)...max(0, surplus)
        var match: Cut?
        for i in inputs {
            for j in outputs {
                let offset = i - j, run = min(6, a.count - i, b.count - j)
                guard offsets.contains(offset),
                      a[i - 1].lastPacket <= b[j - 1].lastPacket,
                      b[j - 1].lastPacket < b[j].firstPacket,
                      distinctiveRun(input: i, output: j, count: run) else { continue }
                if let match {
                    if match.inputs - match.outputs != offset { return nil }
                } else {
                    match = Cut(inputs: i, outputs: j, lag: b[j].observed - a[i].observed,
                                review: i > 1 || j > 1 || !a[0].agrees(with: b[0]), followingPairs: run - 1)
                }
            }
        }
        return match
    }

    private func distinctiveRun(input i: Int, output j: Int, count: Int) -> Bool {
        let a = source.closed, b = reply.closed
        var transitions = 0, literals = Set<String>()
        if i == 1, j == 1, a[0].question == b[0].question, a[0].question != a[1].question { transitions = 1 }
        for k in 0..<count {
            let left = a[i + k], right = b[j + k]
            guard left.lastPacket <= right.lastPacket, left.agrees(with: right) else { return false }
            if k > 0, left.question != a[i + k - 1].question { transitions += 1 }
            // Count independent observations, not several tokens inside one answer.
            if !left.numbers.isEmpty, left.numbers == right.numbers { literals.insert(left.numbers) }
            else if let name = left.names.intersection(right.names).min() { literals.insert(name) }
        }
        return transitions >= 2 || literals.count >= 2
    }

    /// A local overlap can leave an otherwise ordinary stream stuck at
    /// the very first disputed pair. Look past it for two *new* exchanges.
    /// We require a balanced prefix, progress past both of its last words,
    /// and a complete exchange before the next input finishes. A stream
    /// that simply stays one reply behind cannot pass this boundary.
    private func rejoinedBoundary() -> Cut? {
        let a = source.closed, b = reply.closed
        let last = min(a.count, b.count) - 2
        guard last >= 2 else { return nil }
        // Most disruptions are short. If the backlog is large, also
        // inspect the newest opportunities without rescanning the session.
        let candidates = Array(2...min(4, last)) + (last > 4 ? Array(max(5, last - 2)...last) : [])
        for i in candidates {
            let input = a[i], output = b[i], next = a[i + 1], following = b[i + 1]
            guard a[i - 1].lastPacket < output.firstPacket, b[i - 1].lastPacket < input.lastPacket,
                  input.lastPacket <= output.lastPacket, output.lastPacket < next.lastPacket,
                  next.lastPacket <= following.lastPacket, output.lastPacket < following.firstPacket,
                  input.end > a[i - 1].end, next.end > input.end,
                  input.compatibleRange(with: output), next.compatibleRange(with: following) else { continue }
            return Cut(inputs: i, outputs: i, lag: 0, review: true)
        }
        return nil
    }

    private func nextCut(witnessed: Bool) -> Cut? {
        let a = source.closed, b = reply.closed
        guard let first = a.first, let response = b.first,
              let next = a.dropFirst().first ?? source.draft,
              let following = b.dropFirst().first ?? reply.draft else { return nil }
        let ordinary = Cut(inputs: 1, outputs: 1, lag: response.observed - first.observed)
        if witnessed { return ordinary }
        // Independent exchanges. An input transcript can trail its own
        // output, so do not require both halves in any fixed wire order.
        if first.agrees(with: response), response.lastPacket < next.firstPacket, next.firstPacket <= following.firstPacket,
           first.lastPacket < following.firstPacket, next.end > first.end {
            return ordinary
        }
        guard a.count >= 2, b.count >= 2 else { return nil }

        // Extra target fragments before the next exchange stay together.
        let split = b.prefix { $0.lastPacket < next.firstPacket }.count
        if split > 1, split < b.count, first.lastPacket <= response.firstPacket,
           next.lastPacket <= b[split].firstPacket {
            return Cut(inputs: 1, outputs: split, lag: b[split - 1].observed - first.observed)
        }

        // The following input may have *started* while this reply was
        // arriving. Its last words are still in flight at the end of the
        // first reply, and then a distinct second exchange follows.
        if first.agrees(with: response), first.lastPacket <= response.lastPacket, response.lastPacket < next.lastPacket,
           next.lastPacket <= following.lastPacket, response.observed < following.observed {
            return ordinary
        }

        // A backlog can drain during a pause or after stop. Use two distinct
        // outputs beyond the last source observation, plus in-order progress
        // on each side, before accepting FIFO. Never create an offset just
        // because one would make the measured lags more uniform.
        if a.count == b.count, source.draft == nil, reply.draft == nil,
           b[b.count - 2].observed >= a.last!.observed, b.last!.observed > b[b.count - 2].observed,
           a.indices.allSatisfy({ i in
               a[i].lastPacket <= b[i].lastPacket && a[i].agrees(with: b[i]) &&
                   (i == 0 || (a[i - 1].end < a[i].end && b[i - 1].observed < b[i].observed))
           }) {
            var backlog = ordinary
            backlog.followingPairs = a.count - 2
            return backlog
        }
        return supportedBoundary() ?? rejoinedBoundary()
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
        // Apply a boundary together with the run that established it.
        // Re-evaluating that shrinking run could lose its last contrast and
        // strand it beside the next unrelated omission. Keep its tail open.
        var witnessed = 0
        while let cut = nextCut(witnessed: witnessed > 0) {
            witnessed = max(witnessed - 1, cut.followingPairs)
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
            start = a.last?.end ?? start
            if !cut.review, cut.lag > 0 {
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
                                             from: from, gap: gap, frontier: frontier)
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
                let uncertain = !b.isEmpty && (a.count != 1 || b.count != 1)
                result.pending = [span(a, b, from: from, review: uncertain)]
            }
        }
        result.publishLast = finishing || terminal
        return result
    }

    private struct Preview {
        var left = 0, right = 0
        var sourceEnd: Double?, replyEnd: Double?
    }
    private var preview = Preview()

    private mutating func independentRows(_ inputs: ArraySlice<Phrase>, _ outputs: ArraySlice<Phrase>,
                                          from: Double, gap: Int?, frontier: Int) -> [TranscriptSegment] {
        var rows: [TranscriptSegment] = []
        // A detached reply has its own observation window. Moving the
        // source cursor to its arrival would shrink or erase the next cue.
        var inputTime = preview.sourceEnd ?? from, outputTime = preview.replyEnd ?? from
        var left = inputs, right = outputs
        // Closing marks can still be appended to the last item of each track.
        while !left.isEmpty || !right.isEmpty {
            let row: TranscriptSegment
            if let input = left.first, right.first.map({ input.lastPacket <= $0.lastPacket }) ?? true {
                let unpaired = !reply.isEmpty && left.startIndex < (gap ?? source.count)
                row = span(left.prefix(1), [], from: inputTime, review: unpaired)
                inputTime = row.end
                left = left.dropFirst()
                if input.lastPacket < frontier { preview.left += 1; preview.sourceEnd = row.end }
            } else if let output = right.first {
                row = span([], right.prefix(1), from: outputTime, review: true)
                outputTime = row.end
                right = right.dropFirst()
                if output.lastPacket < frontier { preview.right += 1; preview.replyEnd = row.end }
            } else { break }
            rows.append(row)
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
        else if a.count == 1, b.count == 1, let input = a.first, let output = b.first,
                !input.compatibleRange(with: output) { row.translationNeedsReview = true }
        return row
    }
}
