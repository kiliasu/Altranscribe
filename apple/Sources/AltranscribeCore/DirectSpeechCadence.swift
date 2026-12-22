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
        var isInterjection = false

        /// Names and product codes sometimes survive a language change
        /// verbatim. Only a repeated *sequence* of distinct shared tokens
        /// can anchor the two tracks, never a single name or sentence count.
        mutating func collectAnchors() {
            if text.utf8.count <= 16 {
                let sounds = text.lowercased().filter(\.isLetter)
                isInterjection = ["嗯", "嗯嗯", "唔", "呃", "hm", "hmm", "hhm", "mm", "ahm", "uh", "um"].contains(sounds)
            }
            // Ordinary prose can contain numeric letters (e.g. 一 in 一起).
            // Only compare explicit ASCII digits.
            numbers = text.split { !$0.isASCII || !$0.isNumber }.joined(separator: " ")
            let words = text.split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
            names = Set(words.filter { word in
                word.count >= 3 && word.contains(where: { $0.isUppercase }) &&
                (word.dropFirst().contains(where: { $0.isUppercase }) || word.contains(where: { $0.isNumber }))
            }.map(String.init))
        }

        func agrees(with other: Phrase) -> Bool {
            question == other.question && isInterjection == other.isInterjection &&
                (numbers.isEmpty || other.numbers.isEmpty || numbers == other.numbers)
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

    /// Whether what is still open has as many sentences on one side as on the other.
    var isEven: Bool {
        guard source.count == reply.count, let input = source.last, let target = reply.last else { return source.isEmpty && reply.isEmpty }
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
        return revision(at: .live)
    }

    mutating func finish(drained: Bool) -> Revision? {
        guard !settled else { return nil }
        hasPair = pairAvailable
        // A transport loss still publishes every received word. It does
        // not mean that all outstanding replies have had time to arrive.
        let result = revision(at: drained ? .drained : .interrupted)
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
                // An extra output can be hidden by another sentence in
                // flight. Two distinct shared literals can locate a new
                // boundary even when the inventory suggests no surplus.
                let needsAnchor = !offsets.contains(offset)
                if needsAnchor, a[i].numbers.isEmpty, a[i].names.isEmpty { continue }
                guard a[i - 1].lastPacket <= b[j - 1].lastPacket,
                      b[j - 1].lastPacket < b[j].firstPacket,
                      distinctiveRun(input: i, output: j, count: run, needsAnchor: needsAnchor) else { continue }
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

    private func distinctiveRun(input i: Int, output j: Int, count: Int, needsAnchor: Bool) -> Bool {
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
            if needsAnchor, k == 0, literals.isEmpty { return false }
        }
        return literals.count >= 2 || (!needsAnchor && transitions >= 2)
    }

    /// A short backchannel, missing line or merge can interrupt a run
    /// of separate exchanges. Require the *same* pattern on both sides:
    /// distinct input and reply packets, no overlap with the next exchange
    /// and a consistent response window. Keep both possible inputs together.
    /// Without a content clue, wait for the final inventory before acting.
    private func localInterruption(drained: Bool) -> Cut? {
        let a = source.closed, b = reply.closed
        guard a.count >= 4, b.count >= 3, a.count > b.count,
              delays.count >= 2, let delay, a[1].lastPacket <= b[0].lastPacket,
              b[0].lastPacket < a[2].firstPacket else { return nil }
        let tolerance = max(Self.clockJitter, delays.map { abs($0 - delay) }.sorted()[delays.count / 2] * 2)
        func onTime(_ input: Phrase, _ output: Phrase) -> Bool {
            let lag = output.observed - input.observed
            return abs(lag - delay) <= tolerance
        }
        let aside = a[0].isInterjection != a[1].isInterjection && !b[0].isInterjection
        guard (aside || drained), onTime(a[0], b[0]) || onTime(a[1], b[0]) else { return nil }
        for j in 1...2 {
            let input = a[j + 1], output = b[j]
            guard b[j - 1].lastPacket < input.firstPacket,
                  input.lastPacket <= output.lastPacket, input.compatibleRange(with: output),
                  onTime(input, output) else { return nil }
        }
        if a.count > 4, b[2].lastPacket >= a[4].firstPacket { return nil }
        return Cut(inputs: 2, outputs: 1, lag: 0, review: true)
    }

    /// Resolve a backlog only after the provider's remaining text has
    /// been drained. An extra translation packet can balance *every*
    /// intermediate prefix while a whole sentence is still in flight.
    /// Keep those prefixes revisable, including after a save to disk.
    private func settledBacklog(from origin: Double) -> [TranscriptSegment]? {
        let a = source.closed, b = reply.closed
        guard source.draft == nil, reply.draft == nil, a.count >= 2,
              b.count == a.count || b.count == a.count + 1 else { return nil }

        // Accept one compact split only if the two whole sentences form
        // the unique burst inside an otherwise continuous run. Never cut
        // words or manufacture two times from one packet.
        var split: Int?
        if b.count > a.count {
            guard a.count >= 4 else { return nil }
            for i in 0..<(a.count - 1) {
                let gap = b[i + 1].observed - b[i].observed
                let before = i > 0 ? b[i].observed - b[i - 1].observed : a[1].observed - a[0].observed
                let after = b[i + 2].observed - b[i + 1].observed
                guard gap >= 0, gap * 2 < min(before, after),
                      b[i].lastPacket < b[i + 1].firstPacket,
                      a[i].lastPacket <= b[i].lastPacket else { continue }
                guard split == nil else { return nil }
                split = i
            }
            guard split != nil else { return nil }
        }

        var rows: [TranscriptSegment] = [], lags: [Double] = []
        var from = origin, depth: Int?, observedInputs = 0, steady = true
        for i in a.indices {
            let j = i + ((split ?? a.count) < i ? 1 : 0)
            let k = j + (split == i ? 1 : 0)
            let input = a[i], answer = b[k]
            guard input.lastPacket <= answer.lastPacket,
                  (i == 0 || (a[i - 1].end < input.end && b[j - 1].lastPacket < b[j].firstPacket &&
                              b[j - 1].observed < answer.observed)),
                  (split == i || input.compatibleRange(with: answer)) else { return nil }
            while observedInputs < a.count, a[observedInputs].lastPacket <= answer.lastPacket { observedInputs += 1 }
            // A regular queue drains from the same depth at the end.
            let ahead = observedInputs - i - 1
            if let depth { steady = steady && ahead == min(depth, a.count - i - 1) }
            else { depth = ahead }
            lags.append(answer.observed - input.observed)
            rows.append(span(a[i...i], b[j...k], from: from, review: split == i))
            from = input.end
        }
        let center = lags.sorted()[lags.count / 2]
        let supported = a.count >= 3 || delays.contains { abs($0 - center) <= Self.clockJitter }
        if supported, lags.allSatisfy({ abs($0 - center) <= Self.clockJitter * 2 }),
           distinct(lags, from: 0) { return rows }

        // A second pattern is a reply following each subsequent input
        // by a similar interval, even as sentence lengths vary. Only use
        // it when the queue drains with the expected final replies.
        guard let depth, depth > 0, steady, split == nil, a.count - depth >= 3,
              b[b.count - 2].lastPacket >= a.last!.lastPacket else { return nil }
        let offsets = (depth..<a.count).map { b[$0 - depth].observed - a[$0].observed }
        guard distinct(offsets, from: depth) else { return nil }
        return rows
    }

    /// A split and an omission can exactly cancel in both the counts
    /// and queue depth. On the measured clock each partner must fit
    /// better than either neighbouring alternative.
    private func distinct(_ offsets: [Double], from start: Int) -> Bool {
        let a = source.closed, center = offsets.sorted()[offsets.count / 2]
        for i in 1..<offsets.count {
            let spacing = a[start + i].observed - a[start + i - 1].observed
            let earlier = offsets[i - 1] - center, later = offsets[i] - center
            let alternative = min(abs(earlier - spacing), abs(later + spacing))
            if max(abs(earlier), abs(later)) + Self.clockJitter >= alternative { return false }
        }
        return true
    }

    private func nextCut(witnessed: Bool, drained: Bool) -> Cut? {
        let a = source.closed, b = reply.closed
        guard let first = a.first, let response = b.first,
              let next = a.dropFirst().first ?? source.draft,
              let following = b.dropFirst().first ?? reply.draft else { return nil }
        let ordinary = Cut(inputs: 1, outputs: 1, lag: response.observed - first.observed)
        if witnessed { return ordinary }
        // A split can straddle the next input. Even an apparently
        // alternating stream then stays one sentence off. Keep a burst
        // open when its two parts are closer together than either the
        // original speech or the first response to it. A new fragment
        // can still extend the reply and remove the ambiguity.
        if first.lastPacket <= response.firstPacket, response.lastPacket < next.firstPacket,
           next.lastPacket <= following.firstPacket,
           2 * (following.observed - response.observed) < min(next.observed - first.observed, ordinary.lag) {
            return supportedBoundary()
        }
        // Independent exchanges. An input transcript can trail its own
        // output, so do not require both halves in any fixed wire order.
        if response.lastPacket < next.firstPacket, next.firstPacket <= following.firstPacket,
           first.lastPacket < following.firstPacket, next.end > first.end {
            // Differing punctuation within a self-contained exchange is a
            // local review, not a reason to strand every following reply.
            return Cut(inputs: 1, outputs: 1, lag: ordinary.lag, review: !first.compatibleRange(with: response))
        }
        guard a.count >= 2, b.count >= 2 else { return nil }

        // A reply already in progress before a short interjection can
        // finish after it. If both tracks independently contain that
        // interjection (or the same literal) as the next *whole* phrase,
        // the first answer need not absorb it.
        if response.firstPacket < next.firstPacket, response.lastPacket < following.firstPacket,
           next.lastPacket < following.firstPacket, first.compatibleRange(with: response),
           next.compatibleRange(with: following),
           next.isInterjection || (!next.numbers.isEmpty && next.numbers == following.numbers) ||
               !next.names.isDisjoint(with: following.names) {
            return ordinary
        }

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
        // on each side, before accepting FIFO. Equal counts alone could hide
        // a split and an omission, so the measured clock has to agree.
        if a.count == b.count, source.draft == nil, reply.draft == nil,
           b[b.count - 2].observed >= a.last!.observed, b.last!.observed > b[b.count - 2].observed,
           a.indices.allSatisfy({ i in
               a[i].lastPacket <= b[i].lastPacket && a[i].agrees(with: b[i]) &&
                   (i == 0 || (a[i - 1].end < a[i].end && b[i - 1].observed < b[i].observed))
           }), distinct(a.indices.map { b[$0].observed - a[$0].observed }, from: 0) {
            var backlog = ordinary
            backlog.followingPairs = a.count - 2
            return backlog
        }

        return supportedBoundary() ?? localInterruption(drained: drained)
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

    private enum Boundary { case live, interrupted, drained }

    private mutating func revision(at boundary: Boundary) -> Revision {
        // Both kinds of stop separate text that began after the very
        // last output. Only a full drain can resolve a disputed backlog.
        let finishing = boundary != .live
        var result = Revision()
        // Apply a boundary together with the run that established it.
        // Re-evaluating that shrinking run could lose its last contrast and
        // strand it beside the next unrelated omission. Keep its tail open.
        var witnessed = 0
        while let cut = nextCut(witnessed: witnessed > 0, drained: boundary == .drained) {
            witnessed = max(witnessed - 1, cut.followingPairs)
            let a = source.closed.prefix(cut.inputs), b = reply.closed.prefix(cut.outputs)
            if max(cut.inputs, cut.outputs) > 4 {
                // A late anchor need not imply any pairing in the old,
                // ambiguous prefix. Preserve its separate observations.
                preview = Preview()
                result.committed += independentRows(a, b, from: start ?? 0, gap: nil,
                                                   frontier: 0, boundary: a.last?.end)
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
            if !cut.review, cut.inputs == 1, cut.outputs == 1, cut.lag > 0 {
                delays.append(cut.lag)
                if delays.count > 7 { delays.removeFirst() }
            }
            source.closed.removeFirst(cut.inputs)
            reply.closed.removeFirst(cut.outputs)
        }

        let from = start ?? 0
        if boundary == .drained, let resolved = settledBacklog(from: from) {
            result.pending = resolved
            result.publishLast = true
            return result
        }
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
                                          from: Double, gap: Int?, frontier: Int,
                                          boundary: Double? = nil) -> [TranscriptSegment] {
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
                // Once the next exchange is located, a late independent
                // reply must not sort into that exchange. Keep the excess
                // together in the last known interval of the disputed
                // source range, without inventing individual cue times.
                if let boundary, output.end >= boundary {
                    var tail = span([], right, from: outputTime, review: true)
                    tail.end = max(outputTime, boundary)
                    row = tail
                    right = right.dropFirst(right.count)
                } else {
                    row = span([], right.prefix(1), from: outputTime, review: true)
                    right = right.dropFirst()
                }
                outputTime = row.end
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
