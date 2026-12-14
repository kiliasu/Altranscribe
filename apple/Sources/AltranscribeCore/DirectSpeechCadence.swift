/// Measured phrase boundaries are independent of display rows. A single
/// packet can cover several sentences, so it supplies at most one time.
struct DirectSpeechCadence {
    struct Phrase {
        var text: String
        let start: Double
        var end: Double
    }
    private struct Track {
        var phrases: [Phrase] = []
        var draft: Phrase?

        mutating func append(_ delta: String, at time: Double) -> Bool {
            if draft == nil { draft = Phrase(text: "", start: time, end: time) }
            draft?.text += delta
            draft?.end = time
            guard let draft, CloudSpeechState.sentences(in: draft.text).complete else { return false }
            phrases.append(draft)
            self.draft = nil
            return true
        }

        mutating func removePrefix(_ text: String) -> Bool {
            var rest = text[...], count = 0
            while !rest.isEmpty {
                guard count < phrases.count, rest.hasPrefix(phrases[count].text) else { return false }
                rest = rest.dropFirst(phrases[count].text.count)
                count += 1
            }
            phrases.removeFirst(count)
            return true
        }
    }

    struct Block {
        let source: String
        let target: String
        let end: Double
    }
    struct Plan {
        var revisions: [Block] = []
        var prefixes: [Block] = []
        let tail: String
        var translation: String?
        var regroup = false
    }
    private var sources = Track(), replies = Track()
    private var candidate: (source: Int, target: Int)?
    private var repeating = false
    // If an opening merge could instead be a larger delay, keep its
    // observed boundaries. An independent catch-up can revise those IDs.
    private var published: [Int] = []
    private var usedReplies = 0

    var holding: Bool {
        if candidate != nil { return true }
        guard let last = sources.phrases.last, let next = sources.draft, last.end < next.start else { return false }
        guard let target = replies.phrases.last else { return true }
        return target.end <= last.end || target.end > next.start
    }

    /// The old draft can give way to a new ID after several packets
    /// of its successor have already arrived. Keep their actual clocks.
    mutating func advance(past prefix: TranscriptSegment) {
        guard published.isEmpty, sources.removePrefix(prefix.text),
              replies.removePrefix(prefix.translation ?? "") else { self = Self(); return }
        repeating = false
        candidate = nil
    }

    private func block(_ left: Range<Int>, _ right: Range<Int>) -> Block {
        Block(source: sources.phrases[left].map(\.text).joined(),
              target: replies.phrases[right].map(\.text).joined(), end: sources.phrases[left.upperBound - 1].end)
    }

    mutating func observe(input: String?, output: String?, at end: Double) -> Plan? {
        if let input, !input.isEmpty {
            guard output?.isEmpty != false else { self = Self(); return nil }
            if sources.append(input, at: end) { return overlap() }
        } else if let output, !output.isEmpty, replies.append(output, at: end) {
            return catchUp()
        }
        return nil
    }

    /// Observe A. → B opens → a. → B closes twice before trusting the
    /// pattern. Keep any merge or split inside a witnessed span together.
    private mutating func overlap() -> Plan? {
        let s = sources.phrases.count - 1, t = replies.phrases.count
        let previous = candidate
        candidate = nil
        guard s > 0, let next = sources.phrases.last, let reply = replies.phrases.last,
              replies.draft == nil, sources.phrases[s - 1].end < next.start,
              next.start < reply.end, reply.end < next.end, t > usedReplies else {
            repeating = false
            return nil
        }
        var plan = Plan(tail: next.text)
        var left = published.last ?? 0
        if !repeating || left != s - 1 {
            guard let previous, previous.source == s - 1, previous.source > left,
                  previous.target > usedReplies, previous.target < t else {
                candidate = (s, t)
                return nil
            }
            plan.prefixes.append(block(left..<previous.source, usedReplies..<previous.target))
            left = previous.source
            published.append(left)
            usedReplies = previous.target
        }
        plan.prefixes.append(block(left..<s, usedReplies..<t))
        published.append(s)
        usedReplies = t
        if s == t {
            // No offset to revisit. Keep just the unanswered input.
            self = Self()
            sources.phrases = [next]
        }
        repeating = true
        return plan
    }

    /// Whole packets have no open successor to bracket a reply. Require
    /// separate source and reply clocks with a consistent positive delay
    /// across the run, including a reply which overtook the earlier cut.
    private mutating func catchUp() -> Plan? {
        let a = sources.phrases, b = replies.phrases
        let next = sources.draft
        guard a.count == b.count, a.count >= 2, a[1].start < b[0].end, let last = a.last,
              next == nil || (!published.isEmpty && b[b.count - 2].end >= last.end) else { return nil }
        let lag = b[0].end - a[0].end
        let matched = a.indices.allSatisfy { i in
            let delay = b[i].end - a[i].end
            // Allow two 100 ms capture frames of scheduling jitter.
            return delay > 0 && abs(delay - lag) <= 0.2
                && (i == 0 || (a[i - 1].end < a[i].end && b[i - 1].end < b[i].end))
        }
        // A second reply after the last input may be a split or a
        // delayed catch-up. Withdraw ambiguous cuts if the clocks disagree.
        guard matched || (!published.isEmpty && b[b.count - 2].end >= last.end) else { return nil }
        // The next source may already be open. Its partial text has no
        // matching reply and must never absorb this correction.
        var plan = Plan(tail: next?.text ?? last.text, translation: next == nil ? b.last?.text : nil, regroup: !matched)
        var index = 0
        for cut in published {
            plan.revisions.append(block(index..<cut, index..<cut))
            index = cut
        }
        let limit = next == nil ? a.count - 1 : a.count
        while index < limit {
            plan.prefixes.append(block(index..<(index + 1), index..<(index + 1)))
            index += 1
        }
        self = Self()
        sources.draft = next
        if !matched {
            sources.phrases = [Phrase(text: a.map(\.text).joined(), start: a[0].start, end: last.end)]
            replies.phrases = [Phrase(text: b.map(\.text).joined(), start: b[0].start, end: b[b.count - 1].end)]
        }
        return plan
    }
}
