import Foundation
import AltranscribeCore

/// Brings what a live session hears into its transcript, as the Mac app does: finished sentences settle, the line still
/// being spoken is replaced as it grows, and a direct translation keeps its line provisional until the stream moves on.
struct LiveTranscript {
    /// How the change should reach the disk: a growing draft is written at most once a second, anything final at once.
    enum Save: Equatable { case none, soon, now }

    /// The speech model of a direct translation: the service gives the translation with each line.
    let directModel: String?
    var direct: Bool { directModel != nil }
    private var sentences = LiveSentenceAssembler()
    private(set) var partialID: UUID?
    private var directDrafts: [UUID: UUID] = [:]
    /// The newest of OpenAI's timed windows: the one of them whose words and translation may still change.
    private var windowDraft: UUID?

    init(direct model: String?) { directModel = model }

    /// A cloud session's update.
    mutating func apply(_ update: CloudSpeechUpdate, to record: inout TranscriptRecord, provider: SpeechProvider) -> Save {
        apply(update.preceding + (update.finalized ? [update.segment] : []), partial: update.finalized ? nil : update.segment,
              directLine: update.directLine, superseded: update.supersededIDs, to: &record, provider: provider)
    }

    mutating func apply(_ segments: [TranscriptSegment], partial: TranscriptSegment?,
                        directLine: CloudSpeechUpdate.DirectLine? = nil, superseded: [UUID] = [],
                        to record: inout TranscriptRecord, provider: SpeechProvider) -> Save {
        var segments = segments, partial = partial
        if let directModel, (segments + (partial.map { [$0] } ?? [])).contains(where: \.hasTranslation) {
            record.translated(by: directModel, asHeard: true)
        }
        // Direct speech protocols supply bilingual boundaries themselves.
        if directLine == nil { (segments, partial) = sentences.update(segments, partial: partial) }
        let previousDraft: UUID?
        switch directLine {
        case .continuous(let stream):
            if !superseded.isEmpty {
                let retired = Set(superseded)
                record.segments.removeAll { retired.contains($0.id) }
                if let draft = directDrafts[stream], retired.contains(draft) { directDrafts[stream] = nil }
            }
            if segments.contains(where: { $0.id == directDrafts[stream] }) { directDrafts[stream] = nil }
            previousDraft = directDrafts[stream]
            if let partial { directDrafts[stream] = partial.id }
        case .timedWindow:
            previousDraft = nil
        case nil:
            if segments.contains(where: { $0.id == partialID }) { partialID = nil }
            previousDraft = partialID
            if let partial { partialID = partial.id }
        }
        var changed = !superseded.isEmpty, needsSort = false
        if direct, let partial, let previous = previousDraft, previous != partial.id,
           let line = record.segments.lastIndex(where: { $0.id == previous }),
           record.segments[line].translationIsProvisional == true, record.segments[line].hasTranslation,
           record.segments[line].text.contains(where: { !$0.isWhitespace }), record.segments[line].start <= partial.start {
            // The stream has moved on from this line without saying it is final; that comes only when the session
            // closes. A line the stream has left is as final as it gets, so it is kept with its translation now.
            record.segments[line].translationIsProvisional = nil
            record.segments[line].translationSource = nil
            record.segments[line].recoveredTranslation = nil
            changed = true
        }
        for incoming in segments + (partial.map { [$0] } ?? []) {
            var segment = incoming
            if direct {
                if !segment.hasTranslation { segment.translation = nil }
                let provisional = partial?.id == segment.id && segment.hasTranslation
                segment.translationIsProvisional = provisional ? true : nil
                segment.translationSource = provisional ? segment.text : nil
                segment.recoveredTranslation = provisional ? segment.translation : nil
            }
            if segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                (segment.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let line = record.segments.lastIndex(where: { $0.id == segment.id }) {
                    record.segments.remove(at: line); changed = true
                }
                continue
            }
            if let line = record.segments.lastIndex(where: { $0.id == segment.id }) {
                if direct {
                    let old = record.segments[line]
                    if segment.translation == nil, provider != .gemini { segment.recoveredTranslation = old.recoveredTranslation }
                    if segment != old {
                        needsSort = needsSort || old.start != segment.start
                        record.segments[line] = segment
                        changed = true
                    }
                    continue
                }
                if record.segments[line].text != segment.text || record.segments[line].end != segment.end {
                    record.segments[line].text = segment.text
                    record.segments[line].end = segment.end
                    changed = true
                }
                if record.segments[line].start != segment.start {
                    record.segments[line].start = segment.start; changed = true; needsSort = true
                }
                if let translation = segment.translation, record.segments[line].translation != translation {
                    record.segments[line].translation = translation; changed = true
                }
            } else {
                needsSort = needsSort || (record.segments.last.map { $0.start > segment.start } ?? false)
                record.segments.append(segment); changed = true
            }
        }
        if needsSort { record.segments.sort { $0.start < $1.start } }
        var settledWindow = false
        if case .timedWindow = directLine {
            // OpenAI's timed windows settle only when the session closes. Every window but the newest is as good as
            // final once it has its words and their translation, and is kept so: a lost connection or an ended app
            // never takes a shown translation away. A late part of an older window's translation still reaches it.
            windowDraft = record.segments.last?.id
            settledWindow = Self.settle(&record, except: windowDraft)
        }
        guard changed || settledWindow else { return .none }
        return segments.isEmpty && partial != nil && superseded.isEmpty && !settledWindow ? .soon : .now
    }

    /// Direct translations the stream left open, kept as they are where they have both their words and a translation.
    @discardableResult
    static func settle(_ record: inout TranscriptRecord, except open: UUID? = nil) -> Bool {
        var settled = false
        for index in record.segments.indices where record.segments[index].id != open {
            let line = record.segments[index]
            guard line.translationIsProvisional == true, line.hasTranslation,
                  line.text.contains(where: { !$0.isWhitespace }) else { continue }
            record.segments[index].translationIsProvisional = nil
            record.segments[index].translationSource = nil
            record.segments[index].recoveredTranslation = nil
            settled = true
        }
        return settled
    }

    /// The connection went, or didn't confirm the end. A shown direct translation is kept; the line still being heard
    /// goes, to be heard again from the audio with what followed it; the next connection starts afresh.
    mutating func breakOff(in record: inout TranscriptRecord) {
        Self.settle(&record)
        let open = Set([partialID, windowDraft].compactMap { $0 } + directDrafts.values)
        record.segments.removeAll { open.contains($0.id) && !($0.hasTranslation && $0.translationIsProvisional != true) }
        Self.releaseUnanswered(in: &record)
        sentences = LiveSentenceAssembler()
        partialID = nil; windowDraft = nil; directDrafts = [:]
    }

    /// The translations still on their way went with the connection. Of the last lines whose translations came in lines
    /// of their own, those left over once each has one never got theirs: they lack a translation like any other.
    private static func releaseUnanswered(in record: inout TranscriptRecord) {
        var waiting: [Int] = [], answers = 0
        for (index, line) in zip(record.segments.indices, record.segments).reversed() {
            if !line.text.contains(where: { !$0.isWhitespace }) {
                if line.hasTranslation { answers += 1 }
            } else if line.hasTranslation {
                break
            } else if line.translationNeedsReview == true {
                waiting.append(index)
            }
        }
        for index in waiting.dropLast(answers) { record.segments[index].translationNeedsReview = nil }
    }

    /// Where the words that can no longer change end: what was sent after them may still be lost with the connection.
    func settledEnd(of record: TranscriptRecord) -> Double {
        let open = Set([partialID, windowDraft].compactMap { $0 } + directDrafts.values)
        return record.segments.last { !open.contains($0.id) && $0.translationIsProvisional != true }?.end ?? 0
    }
}

extension TranscriptSegment {
    /// Whether the line has words and no translation came for them. A live translation that couldn't be matched to its
    /// line stands in a line of its own beside it: it is there to read, so the words aren't sent for a second one.
    var lacksTranslation: Bool {
        !hasTranslation && translationNeedsReview == nil && text.contains { !$0.isWhitespace }
    }
}

extension TranscriptRecord {
    /// Lines with nothing but a translation, whose words stand in the lines beside them.
    var detachedTranslations: Set<UUID> {
        var found: Set<UUID> = [], stretch: Set<UUID> = [], heard = false
        for line in segments {
            if !line.text.contains(where: { !$0.isWhitespace }) {
                if line.hasTranslation { stretch.insert(line.id) }
            } else if !line.hasTranslation, line.translationNeedsReview != nil {
                heard = true
            } else {
                if heard { found.formUnion(stretch) }
                stretch = []; heard = false
            }
        }
        return heard ? found.union(stretch) : found
    }
}
