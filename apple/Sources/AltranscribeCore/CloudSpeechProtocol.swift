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
    /// Changed rows before this update, committed atomically with it.
    public internal(set) var preceding: [TranscriptSegment] = []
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
    var hasVoice = false, windowHasVoice = false, awaitingOutput = false
    var pending = 0, sequence = 0
    var lastText = ContinuousClock.now, lastAudio = ContinuousClock.now, lastVoice = ContinuousClock.now
    /// When the last Gemini activity ended whose answer is still to come. One that starts sooner is ignored as a whole.
    var activityEnded: ContinuousClock.Instant?
    /// Where in the recording it ended. What is heard while its answer is on the way belongs to the next one.
    private var activityEnd: Double?
    /// The last final text of a Gemini transcription, which the first interim texts after it begin by repeating.
    private var lastFinal = ""
    /// The answer to the last activity's end has come: the same text once more is the same answer, not said again.
    private var answered = false
    /// While a direct translation is drained: from when on a report without words says that no more were heard, how many
    /// reports have come, and how many without words the translation has given since the source had none left.
    var heardOutAfter: ContinuousClock.Instant?
    private var sourceReports = 0, sourceHeardOut = false, emptyReplies = 0
    /// The last words come with the first or the second report after the last sound. One that a slow network has held
    /// up can't be told by its time, but by its number.
    static let firstLateReport = 3
    var commits: [(Double, Double)] = []
    var ranges: [String: (Double, Double)] = [:]
    var lines: [String: TranscriptSegment] = [:]
    var completed: Set<String> = [], eventIDs: Set<String> = []

    var quietBoundary: Bool { quiet >= Self.quietBoundarySeconds || !hasVoice || lastAudio.duration(to: .now) >= .milliseconds(600) }
    /// Whether words of the open activity are on the screen without their final text.
    var showsInterim: Bool { lines[String(sequence)] != nil }
    /// Whether the live translation has given all there is: it reports on each track about once a second, without words
    /// when there are none. Its last words are in once the source has none left and then the translation neither —
    /// asked twice when the two don't come out even, since a translation can pause between sentences, and longer when
    /// words have none at all.
    var directHeardOut: Bool { sourceHeardOut && emptyReplies >= (lines.isEmpty || live.isEven ? 1 : live.pairAvailable ? 2 : 4) }
    var windowShouldCommit: Bool { windowDuration >= Self.maxWindowSeconds || (windowHasVoice && quiet >= Self.quietBoundarySeconds) }
    var activityShouldEnd: Bool { windowHasVoice && (quiet >= Self.quietBoundarySeconds || windowDuration >= Self.maxActivitySeconds) }
    /// Direct translation has no per-sentence acknowledgement. The input and output may arrive separately.
    var directKey: String { "stream:\(sequence)" }
    let streamID = UUID()
    func directLine(for key: String) -> CloudSpeechUpdate.DirectLine? {
        guard direct else { return nil }
        return key.hasPrefix("window:") ? .timedWindow : .continuous(streamID)
    }
    /// Untimed OpenAI input and output deltas end at session.closed.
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
        }
        var alignment: Alignment = .aligned
        var boundary: Boundary?
        /// A possible lag across block boundaries. Two packets may also be
        /// one merged translation, so wait for evidence from the other side.
        var lead: (side: Side, first: Int)?
        /// The output had already started when the next input arrived. Its
        /// closing punctuation may still be in flight.
        var unanswered: TranscriptSegment?
        var witnessedPrefix = false
        var resumedSinceText = false

        mutating func advance() {
            alignment = .aligned
            boundary = nil
            lead = nil
            unanswered = nil
            witnessedPrefix = false
        }
    }
    var directProgress = DirectProgress()
    // Gemini and untimed OpenAI deltas have different completion contracts.
    private var live = DirectSpeechCadence()
    private var firstPending = 0
    private var liveDraft: UUID?

    var directPairAvailable: Bool { live.pairAvailable }
    var directOutputAcknowledged: Bool { live.acknowledged }
    var directTailConfirmed: Bool {
        guard direct, failure == nil else { return false }
        if provider == .compatible { return closed }
        guard !awaitingOutput else { return false }
        return lines.isEmpty ? !hasVoice : live.terminal
    }
    var directKeysInOrder: [String] {
        lines.keys.sorted {
            let a = lines[$0]!.start, b = lines[$1]!.start
            return a == b ? $0.compare($1, options: .numeric) == .orderedAscending : a < b
        }
    }

    static func hasSignal(_ chunk: AudioChunk) -> Bool {
        !chunk.samples.isEmpty && sqrt(chunk.samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(chunk.samples.count)) >= 0.002
    }

    mutating func accept(_ chunk: AudioChunk) {
        if first == nil { first = chunk.start; windowStart = chunk.start }
        let resumed = direct && hasVoice && (quietBoundary || chunk.start - end >= Self.quietBoundarySeconds)
        end = chunk.start + chunk.duration; lastAudio = .now
        let voice = Self.hasSignal(chunk)
        if voice {
            hasVoice = true; windowHasVoice = true; awaitingOutput = true; lastVoice = .now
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

    mutating func startActivity() { activityEnded = nil; activityEnd = nil }
    mutating func endActivity(at end: ContinuousClock.Instant = .now) {
        windowHasVoice = false; windowDuration = 0; activityEnded = end; activityEnd = self.end; answered = false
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

    /// Live WebSockets and offline developer replays use the same decoder.
    mutating func receivePacket(_ data: Data, now: ContinuousClock.Instant = .now) throws -> [CloudSpeechUpdate] {
        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("The API returned an invalid response.")
        }
        var updates = receive(event, now: now)
        if failure != nil { updates += settleDirectOutput(drained: false) }
        return updates
    }

    /// What an OpenAI failure of its own becomes — a server error, a line it couldn't transcribe: a lost connection,
    /// which another one gets past.
    static let passing = AppError("The cloud speech connection was lost. The received text was retained.")

    /// Whether OpenAI's error is one another connection gets past: a failure of its own server, or a line it couldn't
    /// transcribe. Anything else — an invalid request, a refused permission — is a refusal.
    static func passes(_ event: [String: Any], error: [String: Any]?) -> Bool {
        event["type"] as? String == "conversation.item.input_audio_transcription.failed"
            || error?["type"] as? String == "server_error"
    }

    mutating func receive(_ event: [String: Any], now: ContinuousClock.Instant = .now) -> [CloudSpeechUpdate] {
        if let id = event["event_id"] as? String {
            guard eventIDs.insert(id).inserted else { return [] }
            if eventIDs.count > 4096 { eventIDs = [id] }
        }
        if event["type"] as? String == "error" || (event["error"] != nil && !(event["error"] is NSNull)) {
            let error = event["error"] as? [String: Any]
            let code = String(describing: error?["code"] ?? "")
            let rateLimited = ["rate_limit_exceeded", "insufficient_quota", "429"].contains(code) ||
                error?["status"] as? String == "RESOURCE_EXHAUSTED"
            let problem = ServiceProblem(error: error)
            if rateLimited { failure = AppError("HTTP %@. Rate limit or quota exceeded.", "429") }
            else if problem?.unavailableModel == true {
                failure = AppError("The service does not offer %@ to this API key. Choose another model in Settings.", model)
            } else if problem?.refusedKey == true {
                failure = AppError("The service did not accept the API key. Check it in Settings.")
            } else if ["408", "500", "502", "503", "504"].contains(code) ||
                        (code.isEmpty && error?["status"] as? String == "UNAVAILABLE") {
                failure = AppError("The cloud speech connection was lost. The received text was retained.", httpStatus: Int(code))
            } else if provider == .compatible, Self.passes(event, error: error) {
                failure = Self.passing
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
                failure = Self.passing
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
        if (event["voiceActivity"] as? [String: Any])?["type"] as? String == "ACTIVITY_END" { activityEnded = nil }
        guard let content = event["serverContent"] as? [String: Any] else { return [] }
        let interim = (content["interimInputTranscription"] as? [String: Any])?["text"] as? String
        let input = (content["inputTranscription"] as? [String: Any])?["text"] as? String
        let output = (content["outputTranscription"] as? [String: Any])?["text"] as? String
        var updates: [CloudSpeechUpdate] = []
        let generated = content["generationComplete"] as? Bool == true
        let turnEnded = content["turnComplete"] as? Bool == true
        let interrupted = content["interrupted"] as? Bool == true
        if direct {
            if finishing {
                // Before it has heard any language, its reports are blank.
                let blank = content.isEmpty && lines.isEmpty, source = blank || content["inputTranscription"] != nil
                if source { sourceReports += 1 }
                if input?.contains(where: Self.isWord) == true { sourceHeardOut = false; emptyReplies = 0 }
                else if source, sourceReports >= Self.firstLateReport, let heardOutAfter, now >= heardOutAfter { sourceHeardOut = true }
                if output?.contains(where: Self.isWord) == true { emptyReplies = 0 }
                else if blank || content["outputTranscription"] != nil, sourceHeardOut { emptyReplies += 1 }
            }
            let changed = input?.isEmpty == false || output?.isEmpty == false
            let words = input?.contains(where: Self.isWord) == true || output?.contains(where: Self.isWord) == true
            let paused = lastText.duration(to: now) >= directSegmentGap
            if changed { lastText = now }
            if words { awaitingOutput = false }
            // No more captured audio arrives during a drain. Preserve
            // spacing between late events without extending subtitle times.
            let elapsed = lastAudio.duration(to: now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let observed = finishing ? end + (seconds * 10).rounded(.down) / 10 : end
            let revision = live.receive(input: input, output: output, at: end, from: windowStart, observed: observed,
                                        resumed: directProgress.resumedSinceText, paused: paused,
                                        generated: generated, turnEnded: turnEnded,
                                        canAcknowledge: !interrupted && !awaitingOutput)
            if words { directProgress.resumedSinceText = false }
            updates = apply(revision)
        } else {
            if interim != nil || input != nil { lastText = .now }
            if let interim {
                let fresh = Self.withoutRepeat(of: lastFinal, in: interim)
                if fresh.contains(where: Self.isWord) {
                    awaitingOutput = true
                    updates.append(emit(String(sequence), text: fresh)) // Interim text replaces, never appends.
                }
            }
            if let input, !(answered && input == lastFinal) {
                let range = (windowStart, activityEnd ?? end)
                updates.append(emit(String(sequence), text: input, finalized: true, range: range))
                sequence += 1; windowStart = range.1
                if input.contains(where: Self.isWord) { lastFinal = input; answered = true }
            }
            if generated || turnEnded {
                awaitingOutput = false; generationComplete = true; activityEnded = nil
            }
        }
        if interrupted { failure = AppError("Cloud speech ended before all audio was confirmed. The received text was retained.") }
        // modelTurn audio is deliberately ignored. This application never plays cloud output.
        return updates
    }

    /// Gemini hears a little of the activity before along with a new one, and its interim texts begin with those words
    /// until the final text corrects them. Left as they are, a short sentence stands there twice. Whole words are
    /// compared, or characters where words aren't written apart; what is really said again comes back with its final text.
    static func withoutRepeat(of previous: String, in interim: String) -> String {
        func tokens(_ text: String) -> [(word: String, end: String.Index)] {
            var result: [(word: String, end: String.Index)] = [], open = false
            for index in text.indices {
                let character = text[index]
                guard isWord(character) else { open = false; continue }
                let wide = character.unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
                if open, !wide, let last = result.last {
                    result[result.count - 1] = (last.word + character.lowercased(), text.index(after: index))
                } else { result.append((character.lowercased(), text.index(after: index))) }
                open = !wide
            }
            return result
        }
        let before = tokens(previous).map(\.word), now = tokens(interim)
        var shared = min(before.count, now.count)
        while shared > 0, !before.suffix(shared).elementsEqual(now.prefix(shared).lazy.map(\.word)) { shared -= 1 }
        // One character of a longer text can agree by chance.
        guard shared > 1 || (shared == 1 && (now.count == 1 || now[0].word.count > 1)) else { return interim }
        return String(interim[now[shared - 1].end...].drop { !isWord($0) })
    }

    /// Only the open suffix may change. A late resolution can replace several
    /// independent rows; deliver the replacement and the retired IDs as one
    /// transaction so an autosave never contains half of the revision.
    private mutating func apply(_ revision: DirectSpeechCadence.Revision?) -> [CloudSpeechUpdate] {
        guard let revision else { return [] }
        let rows = revision.committed + revision.pending
        guard let last = rows.last else { return [] }
        firstPending -= revision.rewound
        let offset = firstPending + revision.unchanged
        let old = (offset...sequence).compactMap { lines["stream:\($0)"] }
        let ids = Set(rows.map(\.id))
        let retired = old.map(\.id).filter { !ids.contains($0) }
        let final = last.hasTranslation && (revision.publishLast || last.text.isEmpty)
        var preceding: [TranscriptSegment] = []
        for (i, row) in rows.enumerated() {
            let key = "stream:\(offset + i)"
            if i < rows.count - 1, lines[key] != row || row.id == liveDraft { preceding.append(row) }
            lines[key] = row
        }
        for i in rows.count..<max(rows.count, old.count) { lines["stream:\(offset + i)"] = nil }
        sequence = offset + rows.count - 1
        firstPending += revision.committed.count
        liveDraft = final ? nil : last.id
        return [CloudSpeechUpdate(segment: last, finalized: final, directLine: .continuous(streamID),
                                  supersededIDs: retired, preceding: preceding)]
    }

    mutating func settleDirectOutput(drained: Bool = true) -> [CloudSpeechUpdate] {
        let revision = live.finish(drained: drained)
        return apply(revision)
    }

    /// A range can grow on either side. Never use a completion's arrival as a
    /// source offset, or let an earlier output cover a later unanswered source.
    private mutating func appendDirect(input: String?, output: String?) -> [CloudSpeechUpdate] {
        guard input?.isEmpty == false || output?.isEmpty == false else { return [] }
        let inputWords = input?.contains(where: Self.isWord) == true
        let outputWords = output?.contains(where: Self.isWord) == true
        let side: DirectProgress.Side = inputWords && outputWords ? .both : inputWords ? .source : .target
        let delayed = lastText.duration(to: .now) >= directSegmentGap
        if inputWords, let previous = lines[directKey], let target = previous.translation,
           target.contains(where: Self.isWord), Self.sentences(in: previous.text).complete,
           directProgress.unanswered == nil, directProgress.boundary?.firstChange == nil {
            let pause = directProgress.resumedSinceText && delayed && !Self.pendingNumber(in: target)
            let canClose = (directProgress.alignment == .aligned || directProgress.alignment == .caughtUp)
                && Self.sentences(in: previous.text).count == Self.sentences(in: target).count
            if canClose, end > previous.end, !Self.hasAnotherSentence(target), pause {
                startDirectLine(at: end)
            } else if !outputWords || !Self.sentences(in: target).complete {
                directProgress.witnessedPrefix = canClose && directProgress.lead == nil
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
            startDirectLine(at: prefix.end)
            if grouped {
                directProgress.alignment = .grouped
                directProgress.lead = lead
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
        if complete, !paired, directProgress.alignment == .grouped {
            let revisions = settleLag(side, difference: lhs.count - rhs.count, target: &target)
            changes += revisions
            paired = !revisions.isEmpty
        }
        let split = directProgress.alignment == .aligned && paired
        let batch = emitSpan(source, target, until: end, split: split)
        changes += batch
        if complete, let last = batch.last?.segment, directProgress.boundary?.firstChange == nil {
            if !paired, directProgress.alignment == .aligned { directProgress.alignment = .unequal }
            if paired, directProgress.alignment == .grouped, directProgress.lead?.first == sequence {
                // Both texts cover one whole block. Keep it grouped: the
                // interior may contain a merge followed by a split.
                directProgress.lead = nil
            }
            directProgress.boundary = .init(line: last, last: side)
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
            return cut.line
        } else if moreSource || moreTarget {
            let lhs = Self.sentences(in: source), rhs = Self.sentences(in: target)
            if lhs.complete, rhs.complete, lhs.count == rhs.count, directProgress.alignment != .aligned {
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
    }

    private mutating func resolveCaughtUpBatch() {
        guard directProgress.alignment == .caughtUp, let cut = directProgress.boundary,
              cut.firstChange == nil, let target = cut.line.translation,
              Self.sentences(in: cut.line.text).count == Self.sentences(in: target).count else { return }

        _ = emitSpan(cut.line.text, target, until: cut.line.end, split: true)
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

    static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// A long delay is not evidence that the digits after a decimal separator have arrived.
    static func pendingNumber(in value: String) -> Bool {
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

    static func hasAnotherSentence(_ value: String) -> Bool {
        guard let stop = sentenceEnd(in: value) else { return false }
        return value[stop...].contains(where: isWord)
    }

    static func sentenceEnd(in value: some StringProtocol) -> String.Index? {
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
