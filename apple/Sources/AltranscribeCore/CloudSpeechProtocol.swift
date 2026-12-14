import Foundation
import NaturalLanguage

public struct CloudSpeechUpdate: Sendable {
    public let segment: TranscriptSegment
    /// A settled row can be saved and exported, even if a service sends no receipt.
    public let finalized: Bool
    /// A continuous bilingual stream can leave a sentence behind. Independent timestamped
    /// windows accept out-of-order input and output until the service closes the session.
    public enum DirectLine: Sendable, Equatable {
        case continuous(UUID)
        case timedWindow
    }
    public let directLine: DirectLine?
    /// A later reply can invalidate a tentative split. The consumer replaces
    /// just these IDs with the enclosing segment in the same save.
    public internal(set) var supersededIDs: [UUID] = []
}

extension AppSettings {
    public var usesCloudLive: Bool {
        speechProvider == .gemini || (speechProvider == .compatible && URL(string: speechEndpoint)?.host?.lowercased() == "api.openai.com")
    }
    public var usesDirectSpeechTranslation: Bool { usesCloudLive && translate && (cloudDirectTranslation ?? true) }
    public var liveSpeechModel: String { liveSpeechModel(direct: usesDirectSpeechTranslation) }
    /// The Realtime / Live API model for a mode. File transcription models are chosen separately.
    public func liveSpeechModel(direct: Bool) -> String {
        if speechProvider == .gemini {
            return direct ? geminiLiveTranslationModel ?? GeminiSpeechModels.liveTranslation[0]
                          : geminiLiveModel ?? GeminiSpeechModels.liveTranscription[0]
        }
        return direct ? "gpt-realtime-translate" : "gpt-live-transcribe"
    }
    /// What a live session can switch to in that mode; a service with one model offers no choice.
    public func liveSpeechModelChoices(direct: Bool) -> [String] {
        guard speechProvider == .gemini else { return [] }
        let models = direct ? GeminiSpeechModels.liveTranslation : GeminiSpeechModels.liveTranscription
        let current = liveSpeechModel(direct: direct)
        return models.contains(current) ? models : models + [current]
    }
    public mutating func selectLiveSpeechModel(_ model: String, direct: Bool) {
        guard speechProvider == .gemini else { return }
        if direct { geminiLiveTranslationModel = model } else { geminiLiveModel = model }
    }

    func cloudSetup() throws -> [String: Any] {
        let direct = usesDirectSpeechTranslation
        if speechProvider == .compatible {
            if direct {
                return ["type": "session.update", "session": ["audio": [
                    "input": ["transcription": ["model": "gpt-realtime-whisper"]],
                    "output": ["language": targetLanguage]]]]
            }
            guard vocabularyTerms.allSatisfy({ !$0.contains("<") && !$0.contains(">") }) else {
                throw AppError("Vocabulary hints for this model cannot contain < or >.")
            }
            var transcription: [String: Any] = ["model": liveSpeechModel]
            if recognitionLanguage != "auto" { transcription["languages"] = [recognitionLanguage] }
            if !vocabularyTerms.isEmpty { transcription["keywords"] = vocabularyTerms }
            return ["type": "session.update", "session": ["type": "transcription", "audio": ["input": [
                "format": ["type": "audio/pcm", "rate": 24000], "transcription": transcription, "turn_detection": NSNull()]]]]
        }
        guard direct || vocabularyTerms.count <= 1000 else { throw AppError("Gemini accepts up to 1,000 vocabulary terms.") }
        var transcription: [String: Any] = ["languageCodes": recognitionLanguage == "auto" ? [] : [geminiLanguage]]
        if !vocabularyTerms.isEmpty { transcription["customVocabulary"] = vocabularyTerms }
        var setup: [String: Any] = ["model": "models/\(liveSpeechModel)",
                                  "inputAudioTranscription": direct ? [:] : transcription]
        if direct {
            setup["generationConfig"] = ["responseModalities": ["AUDIO"], "translationConfig": [
                "targetLanguageCode": targetLanguage == "zh" ? "zh-Hans" : targetLanguage, "echoTargetLanguage": true]]
            // These fields belong at setup root (as in the official SDK), not generationConfig.
            setup["outputAudioTranscription"] = [String: String]()
        } else {
            setup["generationConfig"] = ["responseModalities": ["TEXT"]]
            // Automatic VAD can end a turn and then miss resumed speech. Explicit activity
            // boundaries keep subsequent audio in the transcription pipeline.
            setup["realtimeInputConfig"] = ["automaticActivityDetection": ["disabled": true]]
        }
        return ["setup": setup]
    }
}

/// Protocol state is separate from socket lifetime so final, interim and duplicate events
/// are reconciled exactly as in Flutter. All times are capture estimates, not word timings.
struct CloudSpeechState {
    /// Local quiet time that ends an OpenAI window or a Gemini activity.
    static let quietBoundarySeconds = 0.6
    /// OpenAI windows commit at least this often, so text keeps arriving while speech continues.
    static let maxWindowSeconds = 20.0
    /// Gemini finalizes an activity only when it ends; continuous sound must not keep one open for minutes.
    static let maxActivitySeconds = 30.0

    let provider: SpeechProvider
    let direct: Bool
    var model = ""
    var directSegmentGap: Duration = .seconds(2)
    var ready = false, closed = false, finishing = false, generationComplete = false
    var failure: AppError?
    var expiringIn: Double?
    var first: Double?, end = 0.0, windowStart = 0.0, windowDuration = 0.0, quiet = 0.0
    var hasVoice = false, windowHasVoice = false, awaitingOutput = false, turnHasText = false
    var unansweredActivities = 0, pending = 0, sequence = 0
    var lastText = ContinuousClock.now, lastAudio = ContinuousClock.now
    var commits: [(Double, Double)] = []
    var ranges: [String: (Double, Double)] = [:]
    var lines: [String: TranscriptSegment] = [:]
    var completed: Set<String> = [], eventIDs: Set<String> = []

    var quietBoundary: Bool { quiet >= Self.quietBoundarySeconds || !hasVoice || lastAudio.duration(to: .now) >= .milliseconds(600) }
    var mayOweText: Bool { provider == .gemini && !direct && unansweredActivities > 0 }
    var windowShouldCommit: Bool { windowDuration >= Self.maxWindowSeconds || (windowHasVoice && quiet >= Self.quietBoundarySeconds) }
    var activityShouldEnd: Bool { windowHasVoice && (quiet >= Self.quietBoundarySeconds || windowDuration >= Self.maxActivitySeconds) }
    /// Direct translation has no per-sentence acknowledgement. The input and output may arrive separately.
    var directKey: String { "stream:\(sequence)" }
    let streamID = UUID()
    func directLine(for key: String) -> CloudSpeechUpdate.DirectLine? {
        guard direct else { return nil }
        return key.hasPrefix("window:") ? .timedWindow : .continuous(streamID)
    }
    /// A completion describes a generation, not a position in the input transcription.
    /// Keep the receipt, the independently growing texts and new sound separate.
    struct DirectProgress {
        enum Side { case source, target, both }
        enum Alignment {
            case aligned
            case unequal       // a merge, split or temporary lag
            case caughtUp      // the lagging side caught up before either side moved on
            case grouped       // several interpretations remain possible
        }
        struct Boundary {
            var line: TranscriptSegment
            let last: Side
            var firstChange: Side?
            var published = false
        }
        var alignment: Alignment = .aligned
        var boundary: Boundary?
        /// A possible lag across block boundaries. Two packets may also be
        /// one merged translation, so wait for evidence from the other side.
        var lead: (side: Side, first: Int)?
        var block: TranscriptSegment?
        /// The output had already started when the next input arrived. Its
        /// closing punctuation may still be in flight.
        var unanswered: TranscriptSegment?
        var witnessedPrefix = false
        var firstOpen = 0
        var resumedSinceText = false
        var outputEnded = false
        var expectsTurnEnd = false

        mutating func advance() {
            alignment = .aligned
            boundary = nil
            lead = nil
            block = nil
            unanswered = nil
            witnessedPrefix = false
            outputEnded = false
        }
    }
    var directProgress = DirectProgress()
    private var directTextSettled: Bool { directProgress.firstOpen > sequence }

    var directPairAvailable: Bool {
        guard let tail = lines[directKey], directProgress.unanswered == nil else { return false }
        return tail.text.contains(where: Self.isWord) && tail.translation?.contains(where: Self.isWord) == true
    }
    /// Generation ends, pauses and joint packets have no source offsets. Use
    /// the same test at all three boundaries. A numerical tie after a disputed
    /// merge cannot by itself release that range.
    private var canCloseDirectRange: Bool {
        guard !cadence.holding, directProgress.alignment == .aligned || directProgress.alignment == .caughtUp,
              let line = lines[directKey], let translation = line.translation else { return false }
        return Self.sentences(in: line.text).count == Self.sentences(in: translation).count
    }

    /// The provider may end a generation before independent input text has
    /// finished. Hold a non-terminal pair open until a clean drain.
    var directOutputAcknowledged: Bool {
        directProgress.outputEnded && directPairAvailable && canCloseDirectRange && directProgress.boundary?.firstChange == nil
    }
    /// A late end during a new fragment cannot vouch for that fragment when
    /// multiple ranges are still open. It remains publishable on a clean stop.
    var directReceiptIsCurrent: Bool {
        directOutputAcknowledged && (directTextSettled || directProgress.firstOpen == sequence)
    }
    var directTailConfirmed: Bool {
        guard direct, failure == nil else { return false }
        if provider == .compatible { return closed }
        guard !awaitingOutput else { return false }
        return lines.isEmpty ? !hasVoice : directTextSettled && directOutputAcknowledged
    }
    var directKeysInOrder: [String] {
        lines.keys.sorted {
            let a = lines[$0]!.start, b = lines[$1]!.start
            return a == b ? $0.compare($1, options: .numeric) == .orderedAscending : a < b
        }
    }

    mutating func accept(_ chunk: AudioChunk) {
        if first == nil { first = chunk.start; windowStart = chunk.start }
        let resumed = direct && hasVoice && (quietBoundary || chunk.start - end >= Self.quietBoundarySeconds)
        end = chunk.start + chunk.duration; lastAudio = .now
        let voice = !chunk.samples.isEmpty && sqrt(chunk.samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(chunk.samples.count)) >= 0.002
        if voice {
            if !windowHasVoice { unansweredActivities += 1 }
            hasVoice = true; windowHasVoice = true; awaitingOutput = true
            if resumed { directProgress.resumedSinceText = true }
        }
        quiet = voice ? 0 : quiet + chunk.duration
        // A Gemini activity stays open through silence and its length is capped only once it holds
        // sound. Counting the silence before it would end the activity a tenth of a second into the
        // first word after a long pause, cutting that word in two.
        if provider == .gemini, !direct, !windowHasVoice { windowDuration = 0 } else { windowDuration += chunk.duration }
    }

    mutating func commit() {
        commits.append((windowStart, end)); pending += 1
        windowStart = end; windowDuration = 0; quiet = 0; windowHasVoice = false
        if pending > 8 { failure = AppError("Cloud transcription could not keep up. The received text was retained.") }
    }

    /// Silent activities need no response. Voice energy may be speech or noise; only a response can confirm it.
    mutating func endActivity() {
        windowHasVoice = false; windowDuration = 0
    }

    mutating func emit(_ key: String, text: String? = nil, translation: String? = nil,
                       finalized: Bool = false, range: (Double, Double)? = nil) -> CloudSpeechUpdate {
        let range = range ?? ranges[key] ?? (windowStart, end)
        var line = lines[key] ?? TranscriptSegment(start: range.0, end: range.1, text: "", estimated: true)
        line.start = range.0; line.end = max(range.0, range.1)
        if let text { line.text = text }
        if let translation { line.translation = translation }
        lines[key] = line
        return CloudSpeechUpdate(segment: line, finalized: finalized, directLine: directLine(for: key))
    }

    mutating func receive(_ event: [String: Any]) -> [CloudSpeechUpdate] {
        if let id = event["event_id"] as? String {
            guard eventIDs.insert(id).inserted else { return [] }
            if eventIDs.count > 4096 { eventIDs = [id] }
        }
        if event["type"] as? String == "error" || (event["error"] != nil && !(event["error"] is NSNull)) {
            let error = event["error"] as? [String: Any]
            let rateLimited = ["rate_limit_exceeded", "insufficient_quota", "429"].contains(String(describing: error?["code"] ?? ""))
            let problem = ServiceProblem(error: error)
            if rateLimited { failure = AppError("HTTP %@. Rate limit or quota exceeded.", "429") }
            else if problem?.unavailableModel == true {
                failure = AppError("The service does not offer %@ to this API key. Choose another model in Settings.", model)
            } else if problem?.refusedKey == true {
                failure = AppError("The service did not accept the API key. Check it in Settings.")
            } else {
                failure = AppError("The cloud speech service rejected the request. Check the model, language and credentials.")
            }
            return []
        }
        if event["type"] as? String == "session.updated" || event["setupComplete"] != nil { ready = true }
        if provider == .compatible {
            switch event["type"] as? String {
            case "input_audio_buffer.committed":
                guard let id = event["item_id"] as? String, !commits.isEmpty else { return invalid() }
                ranges[id] = commits.removeFirst()
                return lines[id] == nil ? [] : [emit(id, finalized: completed.contains(id))]
            case "conversation.item.input_audio_transcription.delta":
                guard let id = event["item_id"] as? String, let delta = event["delta"] as? String else { return invalid() }
                guard !completed.contains(id) else { return [] }
                return [emit(id, text: (lines[id]?.text ?? "") + delta, range: ranges[id] ?? commits.first ?? (windowStart, end))]
            case "conversation.item.input_audio_transcription.completed":
                guard let id = event["item_id"] as? String, let text = event["transcript"] as? String else { return invalid() }
                guard completed.insert(id).inserted else { return [] }
                pending = max(0, pending - 1)
                return [emit(id, text: text, finalized: true, range: ranges[id] ?? commits.first ?? (windowStart, end))]
            case "conversation.item.input_audio_transcription.failed":
                failure = AppError("The cloud speech service rejected the request. Check the model, language and credentials.")
            case "session.input_transcript.delta", "session.output_transcript.delta":
                guard let delta = event["delta"] as? String else { return invalid() }
                let input = event["type"] as? String == "session.input_transcript.delta"
                guard !delta.isEmpty else { return [] }
                guard let elapsed = event["elapsed_ms"] as? Double, elapsed.isFinite, elapsed >= 0 else {
                    return appendDirect(input: input ? delta : nil, output: input ? nil : delta)
                }
                // A timestamp identifies the original window even when its translation arrives late.
                let bucket = Int(elapsed / 5000), key = "window:\(bucket)"
                let start = (first ?? 0) + Double(bucket * 5)
                lastText = .now
                return [emit(key, text: input ? (lines[key]?.text ?? "") + delta : nil,
                             translation: input ? nil : (lines[key]?.translation ?? "") + delta,
                             range: (start, max(start, min(end, start + 5))))]
            case "session.closed":
                guard !closed else { return [] }
                closed = true
                resolveCaughtUpBatch()
                return directKeysInOrder.map { CloudSpeechUpdate(segment: lines[$0]!, finalized: true, directLine: directLine(for: $0)) }
            default: break
            }
            return []
        }
        if let away = event["goAway"] as? [String: Any], !finishing {
            let value = away["timeLeft"] as? String ?? ""
            expiringIn = value.hasSuffix("s") ? (Double(value.dropLast()) ?? 0) : 0
        }
        guard let content = event["serverContent"] as? [String: Any] else { return [] }
        let interim = (content["interimInputTranscription"] as? [String: Any])?["text"] as? String
        let input = (content["inputTranscription"] as? [String: Any])?["text"] as? String
        let output = (content["outputTranscription"] as? [String: Any])?["text"] as? String
        var updates: [CloudSpeechUpdate] = []
        let generated = content["generationComplete"] as? Bool == true
        let turnEnded = content["turnComplete"] as? Bool == true
        let interrupted = content["interrupted"] as? Bool == true
        if direct {
            // Input transcription can be ahead of, or behind, the model's generation.
            // An end carries no text offset. It must never force a cut or reset the quiet clock.
            let ended = generated || (turnEnded && !directProgress.expectsTurnEnd)
            if generated || turnEnded { directProgress.expectsTurnEnd = generated && !turnEnded }
            var source = input, target = output
            updates = attachClosingPunctuation(input: &source, output: &target)
            let changes = appendDirect(input: source, output: target)
            if ended, !interrupted, !awaitingOutput, !directTextSettled,
               lines[directKey]?.translation?.contains(where: Self.isWord) == true {
                directProgress.outputEnded = true
            }
            var committed: [CloudSpeechUpdate]?
            if !interrupted, !awaitingOutput, !directTextSettled,
               directOutputAcknowledged, directProgress.boundary != nil {
                committed = settleDirectOutput()
            } else if ended, !interrupted, !awaitingOutput, !directTextSettled,
                      directProgress.lead == nil, directPairAvailable,
                      let cut = directProgress.boundary, cut.firstChange == nil, !cut.published {
                // A whole merged/split exchange may be saved on its existing ID,
                // but the generation end cannot make that boundary irreversible.
                // A later one-sided delta will revise it on the same ID.
                directProgress.boundary?.published = true
                committed = publishDirectRows()
                directProgress.firstOpen = sequence
            }
            if let committed {
                // A receipt may share a packet with the reply that corrects
                // earlier IDs. The final snapshot supersedes only its own IDs.
                let ids = Set(committed.map { $0.segment.id })
                updates += changes.filter { $0.finalized && !ids.contains($0.segment.id) }
                updates += committed
            } else {
                updates += changes
            }
        } else {
            if interim != nil || input != nil { turnHasText = true; lastText = .now }
            if let interim {
                if !interim.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { awaitingOutput = true }
                updates.append(emit(String(sequence), text: interim)) // Interim text replaces, never appends.
            }
            if let input {
                updates.append(emit(String(sequence), text: input, finalized: true))
                sequence += 1; windowStart = end
            }
            if generated || turnEnded {
                awaitingOutput = false; generationComplete = true
                // A turn's text answers one activity; a second signal for the same turn does not.
                if turnHasText { unansweredActivities = max(0, unansweredActivities - 1) }
                turnHasText = false
            }
        }
        if interrupted { failure = AppError("Cloud speech ended before all audio was confirmed. The received text was retained.") }
        // modelTurn audio is deliberately ignored. This application never plays cloud output.
        return updates
    }

    /// Keep a disputed run on the first visible ID. Internally buffered
    /// paragraph breaks are candidates only, never evidence of alignment.
    private func disputedRange(endingWith last: TranscriptSegment? = nil) -> TranscriptSegment? {
        guard provider == .gemini, let start = directProgress.lead?.first, start < sequence,
              var first = lines["stream:\(start)"], let tail = last ?? lines[directKey] else { return nil }
        let rows = (start..<sequence).compactMap { lines["stream:\($0)"] } + [tail]
        first.end = tail.end
        first.text = rows.map(\.text).joined()
        first.translation = rows.compactMap(\.translation).joined()
        return first
    }

    private mutating func collapseDisputedRange() {
        if let group = disputedRange(), let start = directProgress.lead?.first {
            if let prefix = directProgress.unanswered {
                directProgress.unanswered = disputedRange(endingWith: prefix)
            }
            for i in (start + 1)...sequence { lines["stream:\(i)"] = nil }
            sequence = start
            windowStart = group.start
            lines[directKey] = group
        }
    }

    /// Stop owns the final publication after the socket has drained. A local commit
    /// makes received text available to history, copy and export. It is not a receipt.
    mutating func settleDirectOutput() -> [CloudSpeechUpdate] {
        guard !directTextSettled else { return [] }
        resolveCaughtUpBatch()
        collapseDisputedRange()
        guard let tail = lines[directKey] else { return [] }
        var pending: CloudSpeechUpdate?
        if let prefix = directProgress.unanswered {
            // The next translation never arrived. Keep the complete prefix and leave
            // the new source visibly untranslated and eligible for a later retry.
            lines[directKey] = prefix
            windowStart = prefix.end
            sequence += 1
            pending = emit(directKey, text: String(tail.text.dropFirst(prefix.text.count)),
                           range: (prefix.end, tail.end))
        }
        if provider == .gemini, pending == nil, let translation = tail.translation,
           let last = Self.reviewableEnding(of: tail.text, against: translation) {
            lines[directKey]?.translationTailForReview = last
        }
        var updates = publishDirectRows()
        if let pending { updates.append(pending) }
        directProgress.firstOpen = sequence + 1
        directProgress.boundary = nil
        return updates
    }

    private func publishDirectRows() -> [CloudSpeechUpdate] {
        var updates: [CloudSpeechUpdate] = []
        for index in directProgress.firstOpen...sequence {
            let key = "stream:\(index)"
            if let line = lines[key], line.hasTranslation {
                updates.append(CloudSpeechUpdate(segment: line, finalized: true, directLine: directLine(for: key)))
            }
        }
        return updates
    }

    /// A closing mark can ride on the next delta, even after the other stream has
    /// already started a new line. It cannot count as the new line's translation.
    private mutating func attachClosingPunctuation(input: inout String?, output: inout String?) -> [CloudSpeechUpdate] {
        let preceding = directTextSettled ? sequence : sequence - 1
        guard preceding >= 0 else { return [] }
        let key = "stream:\(preceding)"
        guard var previous = lines[key], var translation = previous.translation else { return [] }
        func attach(_ delta: inout String?, to value: inout String) {
            guard let text = delta, !text.isEmpty else { return }
            let marks = text.prefix { ".。!！?？…؟।’”\"'」』）)]".contains($0) }
            guard !marks.isEmpty else { return }
            value += marks
            delta = String(text.dropFirst(marks.count))
        }
        let current = directTextSettled ? nil : lines[directKey]
        if current?.text.contains(where: Self.isWord) != true { attach(&input, to: &previous.text) }
        if current?.translation?.contains(where: Self.isWord) != true { attach(&output, to: &translation) }
        previous.translation = translation
        guard previous != lines[key] else { return [] }
        lines[key] = previous
        if let group = disputedRange() {
            return [CloudSpeechUpdate(segment: group, finalized: false, directLine: directLine(for: key))]
        }
        return [CloudSpeechUpdate(segment: previous, finalized: true, directLine: directLine(for: key))]
    }

    private var cadence = DirectSpeechCadence()

    private mutating func publishTimedRanges(_ plan: DirectSpeechCadence.Plan, input: String, output: String) -> [CloudSpeechUpdate]? {
        // firstOpen may precede this run when ordinary rows await a receipt.
        let first = directProgress.lead?.first ?? sequence
        guard first >= plan.revisions.count, let pending = disputedRange() ?? lines[directKey],
              pending.id == lines["stream:\(first)"]?.id else { return nil }
        let keys = ((first - plan.revisions.count)..<first).map { "stream:\($0)" }
        let earlier = keys.compactMap { lines[$0] }
        // Never cross a different stream, a manual boundary or a revision
        // which has changed the text since the observations were collected.
        guard pending.text + input == plan.prefixes.map(\.source).joined() + plan.tail,
              earlier.map(\.text) == plan.revisions.map(\.source),
              earlier.map(\.end) == plan.revisions.map(\.end),
              earlier.compactMap(\.translation).joined() + (pending.translation ?? "") + output
                == (plan.revisions + plan.prefixes).map(\.target).joined() + (plan.translation ?? "") else { return nil }
        if plan.regroup, let initial = earlier.first {
            let start = first - earlier.count
            let retired = ((start + 1)...sequence).map { "stream:\($0)" }
            let ids = retired.compactMap { lines[$0]?.id }
            for key in retired { lines[key] = nil }
            sequence = start
            windowStart = initial.start
            directProgress.advance()
            directProgress.firstOpen = start
            directProgress.alignment = .grouped
            let text = earlier.map(\.text).joined() + pending.text + input
            let target = earlier.compactMap(\.translation).joined() + (pending.translation ?? "") + output
            var replacement = emit(directKey, text: text, translation: target, range: (windowStart, end))
            replacement.supersededIDs = ids
            return [replacement]
        }
        var updates: [CloudSpeechUpdate] = []
        for (index, correction) in plan.revisions.enumerated() where earlier[index].translation != correction.target {
            var row = earlier[index]
            row.translation = correction.target
            let key = keys[index]
            lines[key] = row
            updates.append(CloudSpeechUpdate(segment: row, finalized: true, directLine: directLine(for: key)))
        }
        collapseDisputedRange()
        let observations = cadence
        for prefix in plan.prefixes {
            _ = emit(directKey, text: prefix.source, translation: prefix.target, range: (windowStart, prefix.end))
            updates += publishDirectRows()
            directProgress.firstOpen = sequence + 1
            startDirectLine(at: prefix.end)
        }
        cadence = observations
        directProgress.advance()
        let tail = emit(directKey, text: plan.tail, translation: plan.translation, range: (windowStart, end))
        if plan.translation != nil {
            directProgress.boundary = .init(line: tail.segment, last: .target)
        }
        updates.append(tail)
        return updates
    }

    /// A range can grow on either side. Never use a completion's arrival as a
    /// source offset, or let an earlier output cover a later unanswered source.
    private mutating func appendDirect(input: String?, output: String?) -> [CloudSpeechUpdate] {
        guard input?.isEmpty == false || output?.isEmpty == false else { return [] }
        let inputWords = input?.contains(where: Self.isWord) == true
        let outputWords = output?.contains(where: Self.isWord) == true
        let side: DirectProgress.Side = inputWords && outputWords ? .both : inputWords ? .source : .target
        let delayed = lastText.duration(to: .now) >= directSegmentGap
        if directTextSettled {
            guard inputWords || outputWords else { return [] }
            startDirectLine(at: lines[directKey]?.end ?? end)
        } else if inputWords, let previous = lines[directKey], let target = previous.translation,
                  target.contains(where: Self.isWord), Self.sentences(in: previous.text).complete,
                  directProgress.unanswered == nil, directProgress.boundary?.firstChange == nil {
            // A pause with new audio, or a fresh joint utterance after the
            // provider ended its output, can separate an unpunctuated target.
            let pause = directProgress.resumedSinceText && delayed && !Self.pendingNumber(in: target)
            // An output fragment such as "To" + "day" can be carried by
            // the packet that starts the following source sentence.
            let joint = directProgress.outputEnded && target.last?.isLetter == false && output?.first?.isLetter == true
            if canCloseDirectRange, end > previous.end, !Self.hasAnotherSentence(target), pause || joint {
                startDirectLine(at: pause ? end : previous.end)
            } else if !outputWords || !Self.sentences(in: target).complete {
                directProgress.witnessedPrefix = canCloseDirectRange && directProgress.lead == nil
                directProgress.unanswered = previous
            }
        }
        if let previous = lines[directKey], directProgress.lead == nil {
            let waiting = directProgress.boundary?.firstChange
            if inputWords, !previous.hasTranslation || waiting == .source, Self.sentences(in: previous.text).complete {
                directProgress.lead = (.source, sequence)
            } else if outputWords, previous.text.isEmpty || waiting == .target,
                      let value = previous.translation, Self.sentences(in: value).complete {
                directProgress.lead = (.target, sequence)
            }
        }
        lastText = .now
        if inputWords || outputWords {
            awaitingOutput = false
            directProgress.resumedSinceText = false
        }
        if outputWords { directProgress.outputEnded = false }
        if provider == .gemini, let plan = cadence.observe(input: input, output: output, at: end) {
            if let updates = publishTimedRanges(plan, input: input ?? "", output: output ?? "") { return updates }
            cadence = DirectSpeechCadence()
        }
        let witnessed = output.flatMap { consumePendingTranslation($0) }
        var source = (lines[directKey]?.text ?? "") + (input ?? "")
        var target = (lines[directKey]?.translation ?? "") + (output ?? "")
        var changes: [CloudSpeechUpdate] = []
        if let prefix = witnessed ?? nextBoundary(source, target, delayed: delayed), let earlier = prefix.translation {
            if lines[directKey] != prefix {
                changes.append(emit(directKey, text: prefix.text, translation: earlier, range: (prefix.start, prefix.end)))
            }
            let grouped = witnessed == nil && directProgress.alignment == .grouped
            let lead = directProgress.lead
            let observations = cadence
            startDirectLine(at: prefix.end)
            if grouped {
                directProgress.alignment = .grouped
                directProgress.lead = lead
                if lead != nil { cadence = observations }
            } else {
                cadence = observations
                cadence.advance(past: prefix)
            }
            source = String(source.dropFirst(prefix.text.count))
            target = String(target.dropFirst(earlier.count))
            if witnessed != nil, Self.hasAnotherSentence(source) {
                directProgress.lead = (.source, sequence)
            }
        }
        let lhs = Self.sentences(in: source), rhs = Self.sentences(in: target)
        let complete = lhs.complete && rhs.complete
        var paired = lhs.count == rhs.count
        if !cadence.holding, complete, !paired, directProgress.alignment == .grouped {
            let revisions = settleLag(side, difference: lhs.count - rhs.count, target: &target)
            changes += revisions
            paired = !revisions.isEmpty
        }
        let split = !cadence.holding && directProgress.alignment == .aligned && paired
        let batch = emitSpan(source, target, until: end, split: split)
        changes += batch
        if complete, let last = batch.last?.segment, directProgress.boundary?.firstChange == nil {
            if !paired, directProgress.alignment == .aligned { directProgress.alignment = .unequal }
            if paired, directProgress.alignment == .grouped, directProgress.lead?.first == sequence {
                // Both texts cover one whole block. Keep it grouped: the
                // interior may contain a merge followed by a split.
                directProgress.lead = nil
                directProgress.block = nil
            }
            directProgress.boundary = .init(line: last, last: side)
            if directProgress.alignment != .aligned, directProgress.block == nil,
               min(lhs.count, rhs.count) >= 3 || max(source.count, target.count) >= 160 {
                directProgress.block = last
            }
        }
        if let group = disputedRange() {
            // A new ID tells the app that the previous row is safe to commit.
            // Candidate cuts may still move. Publish only the original ID until
            // an independent catch-up establishes the sides of each cut.
            return [CloudSpeechUpdate(segment: group, finalized: false, directLine: directLine(for: directKey))]
        }
        return changes
    }

    /// The target began before the new source. Wait until both the end of
    /// that target and the beginning of a distinct following target are
    /// observed. Either or both may be in this delta.
    private mutating func consumePendingTranslation(_ delta: String) -> TranscriptSegment? {
        guard var prefix = directProgress.unanswered, let previous = prefix.translation else { return nil }
        let combined = previous + delta
        let before = Self.sentences(in: previous)
        var rest = combined[...]
        for _ in 0..<before.count {
            guard let stop = Self.sentenceEnd(in: rest) else {
                directProgress.unanswered?.translation = combined
                return nil
            }
            rest = rest[stop...]
        }
        guard rest.contains(where: Self.isWord) else {
            directProgress.unanswered?.translation = combined
            return nil
        }
        directProgress.unanswered = nil
        guard directProgress.witnessedPrefix else { return nil }
        prefix.translation = String(combined[..<rest.startIndex])
        return prefix
    }

    /// A merge and a translation lag can look identical over several messages.
    /// Do not publish guessed individual pairs on the next apparent one-to-one
    /// suffix. Keep a bounded bilingual block until a reliable new boundary.
    private mutating func nextBoundary(_ source: String, _ target: String, delayed: Bool) -> TranscriptSegment? {
        guard var cut = directProgress.boundary, let earlier = cut.line.translation else { return nil }
        let left = source.dropFirst(cut.line.text.count), right = target.dropFirst(earlier.count)
        let moreSource = left.contains(where: Self.isWord), moreTarget = right.contains(where: Self.isWord)
        if moreSource && moreTarget {
            // Both sides of another complete exchange have now begun after
            // the saved generation, with no independently outstanding source.
            let difference = Self.sentences(in: cut.line.text).count - Self.sentences(in: earlier).count
            if cut.published, directProgress.lead == nil,
               difference == 0 || (difference > 0 && cut.last == .source),
               Self.sentences(in: left).complete, Self.sentences(in: right).complete {
                // If an intermediate draft grew on this ID, the consumer
                // needs its correction even if the next delta also ends a turn.
                if lines[directKey] == cut.line { directProgress.firstOpen = sequence + 1 }
                directProgress.alignment = .aligned
                return cut.line
            }
            // A and B can arrive in a single packet before a. The following
            // packet can then contain C with b, even after a generation end.
            if provider == .gemini, difference != 0, directProgress.lead == nil {
                directProgress.lead = (difference > 0 ? .source : .target, sequence)
            }
            // Even a joint packet can contain S3 with T2. It cannot settle
            // an already disputed range in Gemini's independently sent streams.
            if provider == .compatible || (directProgress.alignment == .aligned && cut.firstChange != cut.last) {
                return cut.line
            }
            if directProgress.alignment != .caughtUp { directProgress.alignment = .grouped }
            directProgress.boundary = nil
            if let block = directProgress.block, let translation = block.translation {
                let a = Self.sentences(in: source.dropFirst(block.text.count))
                let b = Self.sentences(in: target.dropFirst(translation.count))
                // Leave at least two sentences on each side of a disputed cut.
                if min(a.count, b.count) >= 2, a.complete, b.complete {
                    directProgress.alignment = .grouped
                    return block
                }
            }
        } else if moreSource || moreTarget {
            let lhs = Self.sentences(in: source), rhs = Self.sentences(in: target)
            if moreTarget, cut.last == .target, directProgress.block == cut.line {
                directProgress.block = nil
            }
            if cut.published, moreSource {
                // The next input can make a prior split look numerically even.
                // Hold the observed generation until its other side progresses.
                cut.firstChange = .source
                cut.line.translation = target
                directProgress.boundary = cut
            } else if lhs.complete, rhs.complete, lhs.count == rhs.count, directProgress.alignment != .aligned {
                // Only the lagging stream grew. Wait for the next stable boundary
                // before treating the numerical tie as evidence of a catch-up.
                directProgress.unanswered = nil
                if directProgress.alignment == .unequal {
                    directProgress.alignment = delayed ? .aligned : .caughtUp
                }
                directProgress.boundary = nil
            } else if lhs.complete, rhs.complete,
                      (moreTarget && cut.last == .target) ||
                      (moreSource && cut.last == .source && cut.line.end == end && directProgress.alignment == .aligned) {
                // A second translated sentence may be the tail of a split.
                // Likewise late input for an output-first merge can be fragmented.
                directProgress.boundary = nil
                directProgress.unanswered = nil
                directProgress.alignment = .grouped
            } else {
                if cut.firstChange == nil { cut.firstChange = moreSource ? .source : .target }
                if !moreSource { cut.line.text = source }
                if !moreTarget { cut.line.translation = target }
                directProgress.boundary = cut
            }
        }
        return nil
    }

    /// Keep observed blocks intact for merges. If a stream initially ran ahead
    /// and an independent late reply closes that exact gap, adjust the disputed
    /// boundary on the existing IDs. Never move the source or its timestamps.
    private mutating func settleLag(_ side: DirectProgress.Side, difference: Int,
                                    target: inout String) -> [CloudSpeechUpdate] {
        guard let lead = directProgress.lead, lead.first < sequence,
              (lead.side == .source && side == .target && difference < 0) ||
              (lead.side == .target && side == .source && difference > 0) else { return [] }
        var rows: [(key: String, line: TranscriptSegment, count: Int)] = []
        for index in lead.first..<sequence {
            let key = "stream:\(index)"
            guard let row = lines[key], let text = row.translation else { return [] }
            let a = Self.sentences(in: row.text), b = Self.sentences(in: text)
            guard a.complete, b.complete, a.count - b.count == (index == lead.first ? -difference : 0) else { return [] }
            rows.append((key, row, a.count))
        }
        var rest = (rows.compactMap(\.line.translation).joined() + target)[...]
        var revised: [String] = []
        for row in rows {
            let start = rest.startIndex
            for _ in 0..<row.count {
                guard let cut = Self.sentenceEnd(in: rest) else { return [] }
                rest = rest[cut...]
            }
            revised.append(String(rest.base[start..<rest.startIndex]))
        }
        guard rest.contains(where: Self.isWord) else { return [] }
        target = String(rest)
        directProgress.lead = nil
        directProgress.block = nil
        directProgress.boundary = nil
        directProgress.unanswered = nil
        return zip(rows, revised).map { row, text in
            var line = row.line
            line.translation = text
            lines[row.key] = line
            return CloudSpeechUpdate(segment: line, finalized: true, directLine: directLine(for: row.key))
        }
    }

    private mutating func startDirectLine(at time: Double) {
        sequence += 1
        windowStart = time
        directProgress.advance()
        cadence = DirectSpeechCadence()
    }

    private mutating func resolveCaughtUpBatch() {
        guard !cadence.holding, directProgress.alignment == .caughtUp, let cut = directProgress.boundary,
              cut.firstChange == nil, let target = cut.line.translation,
              Self.sentences(in: cut.line.text).count == Self.sentences(in: target).count else { return }
        let ended = directProgress.outputEnded
        _ = emitSpan(cut.line.text, target, until: cut.line.end, split: true)
        directProgress.outputEnded = ended
    }

    private mutating func emitSpan(_ original: String, _ translation: String, until stop: Double,
                                    split: Bool) -> [CloudSpeechUpdate] {
        var source = original, target = translation
        var updates: [CloudSpeechUpdate] = []
        while let (left, right) = Self.bilingualCut(source, target, splitSentences: split) {
            let spoken = String(source[..<left])
            let time = windowStart + (stop - windowStart) * Double(spoken.count) / Double(source.count)
            updates.append(emit(directKey, text: spoken, translation: String(target[..<right]), range: (windowStart, time)))
            startDirectLine(at: time)
            source = String(source[left...])
            target = String(target[right...])
        }
        updates.append(emit(directKey, text: source, translation: target.allSatisfy(\.isWhitespace) ? nil : target,
                            range: (windowStart, stop)))
        return updates
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// A long delay is not evidence that the digits after a decimal separator have arrived.
    private static func pendingNumber(in value: String) -> Bool {
        guard let last = value.last else { return false }
        return last.isNumber || (".,٫".contains(last) && value.dropLast().last?.isNumber == true)
    }

    /// Count the open sentence too. Two source sentences and just one translation may
    /// mean either a merge or a delay. A single comma/decimal is never a cut.
    static func sentences(in text: some StringProtocol) -> (count: Int, complete: Bool) {
        var rest = text[...], count = 0
        while let stop = sentenceEnd(in: rest) {
            count += 1
            rest = rest[stop...]
        }
        let open = rest.contains(where: isWord)
        return (count + (open ? 1 : 0), count > 0 && !open)
    }

    /// Fewer translated sentences can mean a legitimate merge or a missing
    /// ending. Only the user can decide which. Keep the received text intact.
    fileprivate static func reviewableEnding(of source: String, against target: String) -> String? {
        let translated = sentences(in: target).count
        guard translated > 0, sentences(in: source).count > translated else { return nil }
        var rest = source[...]
        while let stop = sentenceEnd(in: rest), rest[stop...].contains(where: isWord) {
            rest = rest[stop...]
        }
        return String(rest)
    }

    private static func hasAnotherSentence(_ value: String) -> Bool {
        guard let stop = sentenceEnd(in: value) else { return false }
        return value[stop...].contains(where: isWord)
    }

    fileprivate static func sentenceEnd(in value: some StringProtocol) -> String.Index? {
        var hasWord = false
        for i in value.indices {
            let c = value[i]
            if isWord(c) { hasWord = true }
            guard hasWord, ".。!！?？…؟।".contains(c) else { continue }
            var next = value.index(after: i)
            if c == "." {
                // A packet may end at the decimal point of an amount. Wait for the next character.
                if next == value.endIndex, value[value.index(before: i)].isNumber { continue }
                if next < value.endIndex {
                    let previous = value.index(before: i)
                    if value[previous].isNumber && value[next].isNumber { continue }
                    // Internal dots in names such as example.com and U.S. are not sentence stops.
                    if value[next].isLetter, value[previous].isLetter,
                       value[next].isLowercase || previous == value.startIndex || value[value.index(before: previous)].isWhitespace { continue }
                }
                if !SpeechSentenceBoundary.isComplete(String(value[...i])) { continue }
            }
            while next < value.endIndex, ".。!！?？…؟।’”\"'」』）)]".contains(value[next]) {
                next = value.index(after: next)
            }
            return next
        }
        return nil
    }

    private static func bilingualCut(_ source: String, _ target: String, splitSentences: Bool) -> (String.Index, String.Index)? {
        guard splitSentences,
              let left = sentenceEnd(in: source), source[left...].contains(where: isWord),
              let right = sentenceEnd(in: target), target[right...].contains(where: isWord) else { return nil }
        return (left, right)
    }

    private mutating func invalid() -> [CloudSpeechUpdate] {
        failure = AppError("The API returned an invalid response."); return []
    }
}

extension TranscriptRecord {
    /// Only a live, matching Gemini draft can cross this boundary. Recovered
    /// copies read from disk and translations of an older revision stay private.
    /// Keep the failed/interrupted status even when all received text is usable.
    public mutating func retainInterruptedDirectOutput() {
        guard preservesTranslationRanges == true, source != .file,
              status == .failed || status == .interrupted else { return }
        for index in segments.indices where segments[index].translationIsProvisional == true {
            var line = segments[index]
            guard line.translationSource == line.text, line.text.contains(where: { $0.isLetter || $0.isNumber }),
                  let received = line.translation, received == line.recoveredTranslation,
                  received.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            line.translationTailForReview = CloudSpeechState.reviewableEnding(of: line.text, against: received)
            line.translationIsProvisional = nil
            line.translationSource = nil
            line.recoveredTranslation = nil
            segments[index] = line
        }
    }
}

extension TranscriptSegment {
    /// A continuous draft can span many sentences before its two streams settle.
    /// Wrap each side independently, without manufacturing segment IDs or changing
    /// the stored text. The caption panel needs only the trailing sentences.
    public func liveParagraphs(_ value: String, limit: Int? = nil) -> String {
        guard estimated, translationIsProvisional == true, recoveredTranslation != nil else { return value }
        var lines: [Substring] = []
        func wrap(_ text: Substring) {
            // Without punctuation, the display still needs short paragraphs.
            // A word boundary in one language says nothing about the other.
            guard text.count > 240 else { lines.append(text); return }
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = value
            var start = text.startIndex
            tokenizer.enumerateTokens(in: start..<text.endIndex) { token, _ in
                if text.distance(from: start, to: token.lowerBound) >= 180 {
                    lines.append(text[start..<token.lowerBound])
                    start = token.lowerBound
                }
                return true
            }
            lines.append(text[start...])
        }
        var rest = value[...]
        while let end = CloudSpeechState.sentenceEnd(in: rest) {
            wrap(rest[..<end])
            rest = rest[end...]
        }
        if !rest.allSatisfy(\.isWhitespace) { wrap(rest) }
        guard lines.count > 1 else { return value }
        return lines.suffix(max(1, limit ?? lines.count))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
    }
}
