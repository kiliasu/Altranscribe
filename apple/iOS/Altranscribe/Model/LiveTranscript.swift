import Foundation
import AltranscribeCore

/// Brings what a live session hears into its transcript, as the Mac app does: finished sentences settle, the line still
/// being spoken is replaced as it grows, and a direct translation keeps its line provisional until the stream moves on.
struct LiveTranscript {
    /// How the change should reach the disk: a growing draft is written at most once a second, anything final at once.
    enum Save: Equatable { case none, soon, now }

    /// A direct speech translation: the service gives the translation with each line.
    let direct: Bool
    private var sentences = LiveSentenceAssembler()
    private(set) var partialID: UUID?
    private var directDrafts: [UUID: UUID] = [:]

    init(direct: Bool) { self.direct = direct }

    /// A cloud session's update.
    mutating func apply(_ update: CloudSpeechUpdate, to record: inout TranscriptRecord, provider: SpeechProvider) -> Save {
        apply(update.preceding + (update.finalized ? [update.segment] : []), partial: update.finalized ? nil : update.segment,
              directLine: update.directLine, superseded: update.supersededIDs, to: &record, provider: provider)
    }

    mutating func apply(_ segments: [TranscriptSegment], partial: TranscriptSegment?,
                        directLine: CloudSpeechUpdate.DirectLine? = nil, superseded: [UUID] = [],
                        to record: inout TranscriptRecord, provider: SpeechProvider) -> Save {
        var segments = segments, partial = partial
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
        guard changed else { return .none }
        if needsSort { record.segments.sort { $0.start < $1.start } }
        return segments.isEmpty && partial != nil && superseded.isEmpty ? .soon : .now
    }
}
