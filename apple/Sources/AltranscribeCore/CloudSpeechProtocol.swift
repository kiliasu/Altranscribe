import Foundation
import NaturalLanguage

public struct CloudSpeechUpdate: Sendable {
    public let segment: TranscriptSegment
    public let finalized: Bool
    /// A continuous bilingual stream can leave a sentence behind. Independent timestamped
    /// windows accept out-of-order input and output until the service closes the session.
    public enum DirectLine: Sendable, Equatable {
        case continuous(UUID)
        case timedWindow
    }
    public let directLine: DirectLine?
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
    /// Only an acknowledgement can seal a Gemini range. Later audio can be speech or a
    /// key click. Track it separately, without turning a sealed translation back into a draft.
    struct DirectProgress {
        var firstOpen = 0
        var inputSeen = false, outputSeen = false
        var outputEnded = false
        var expectsTurnEnd = false
        var audioAfterEnd = 0.0
        struct Boundary {
            let line: TranscriptSegment
            let sourceAhead: Bool
            let followsPair: Bool
        }
        var unmatched: Boundary?
        /// A pair assembled from independent deltas may still grow on either side.
        var lastPair: (id: UUID, together: Bool)?
        func arrivedTogether(_ id: UUID) -> Bool {
            guard let lastPair else { return false }
            return lastPair.id == id && lastPair.together
        }

        mutating func resetEvidence() {
            inputSeen = false
            outputSeen = false
            outputEnded = false
        }
    }
    var directProgress = DirectProgress()
    var directTextConfirmed: Bool { directProgress.firstOpen > sequence }
    var directPairAvailable: Bool {
        guard let tail = lines[directKey], directTextConfirmed || (directProgress.inputSeen && directProgress.outputSeen) else { return false }
        return tail.text.contains(where: Self.isWord) && tail.translation?.contains(where: Self.isWord) == true
    }
    var directTailConfirmed: Bool {
        guard direct, failure == nil else { return false }
        if provider == .compatible { return closed }
        guard !awaitingOutput else { return false }
        return lines.isEmpty ? !hasVoice : directTextConfirmed
    }
    /// An isolated sound after a sealed translation may not elicit any response. Give late
    /// text a chance to arrive. Sustained audio and one-sided text still get the full drain.
    func hasOnlyTrailingSound(upTo duration: Double) -> Bool {
        directTextConfirmed && directProgress.audioAfterEnd > 0 && directProgress.audioAfterEnd <= duration
    }
    var directKeysInOrder: [String] {
        lines.keys.sorted {
            let a = lines[$0]!.start, b = lines[$1]!.start
            return a == b ? $0.compare($1, options: .numeric) == .orderedAscending : a < b
        }
    }

    mutating func accept(_ chunk: AudioChunk) {
        if first == nil { first = chunk.start; windowStart = chunk.start }
        let resumed = direct && hasVoice && quietBoundary
        end = chunk.start + chunk.duration; lastAudio = .now
        let voice = !chunk.samples.isEmpty && sqrt(chunk.samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(chunk.samples.count)) >= 0.002
        if voice {
            if !windowHasVoice { unansweredActivities += 1 }
            hasVoice = true; windowHasVoice = true; awaitingOutput = true
            if direct, provider == .gemini {
                if directTextConfirmed { directProgress.audioAfterEnd += chunk.duration }
                // Do not let a delayed completion of the earlier phrase vouch for a new one.
                if resumed { directProgress.resetEvidence() }
            }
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
                _ = reconcileDirectDraft()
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
            // The Live API sends output before generationComplete, then turnComplete. Input
            // transcription is independent and can arrive after either one.
            let duplicateEnd = turnEnded && directProgress.expectsTurnEnd && output?.contains(where: Self.isWord) != true
            let ended = generated || (turnEnded && !duplicateEnd)
            if generated || turnEnded {
                directProgress.expectsTurnEnd = generated && !turnEnded
            }
            var source = input, target = output
            updates = attachClosingPunctuation(input: &source, output: &target)
            let changes = appendDirect(input: source, output: target, ending: ended)
            if ended {
                lastText = .now
                if directProgress.outputSeen { directProgress.outputEnded = true }
            }
            if !interrupted, canCommitDirectRange,
               ended || lines[directKey].map({ Self.sentences(in: $0.text).complete }) == true {
                updates += confirmDirectRange()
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

    var canCommitDirectRange: Bool {
        failure == nil && !directTextConfirmed && directProgress.outputEnded && directPairAvailable
    }

    /// A clean end or a quiet drain can settle the presentation of an ambiguous range.
    /// Without an output acknowledgement its last translation is still a draft.
    mutating func reconcileDirectDraft() -> [CloudSpeechUpdate] {
        guard directProgress.unmatched != nil else { return [] }
        return appendDirect(input: nil, output: nil, ending: true)
    }

    /// Deliver each confirmed range immediately. A disconnect or an unfinished later
    /// sentence cannot undo it. Never replay an older range on a later turn.
    mutating func confirmDirectRange() -> [CloudSpeechUpdate] {
        guard canCommitDirectRange else { return [] }
        var updates: [CloudSpeechUpdate] = []
        for index in directProgress.firstOpen...sequence {
            let key = "stream:\(index)"
            if let line = lines[key] {
                updates.append(CloudSpeechUpdate(segment: line, finalized: true, directLine: directLine(for: key)))
            }
        }
        directProgress.firstOpen = sequence + 1
        directProgress.unmatched = nil
        directProgress.audioAfterEnd = 0
        directProgress.resetEvidence()
        awaitingOutput = false
        return updates
    }

    /// A closing mark can ride on the next delta, even after the other stream has
    /// already started a new line. It cannot count as the new line's translation.
    private mutating func attachClosingPunctuation(input: inout String?, output: inout String?) -> [CloudSpeechUpdate] {
        guard directProgress.firstOpen > 0 else { return [] }
        let key = "stream:\(directProgress.firstOpen - 1)"
        guard var previous = lines[key], var translation = previous.translation else { return [] }
        func attach(_ delta: inout String?, to value: inout String) {
            guard let text = delta, !text.isEmpty else { return }
            let marks = text.prefix { ".。!！?？…؟।’”\"'」』）)]".contains($0) }
            guard !marks.isEmpty else { return }
            value += marks
            delta = String(text.dropFirst(marks.count))
        }
        let current = directTextConfirmed ? nil : lines[directKey]
        if current?.text.contains(where: Self.isWord) != true { attach(&input, to: &previous.text) }
        if current?.translation?.contains(where: Self.isWord) != true { attach(&output, to: &translation) }
        previous.translation = translation
        guard previous != lines[key] else { return [] }
        lines[key] = previous
        return [CloudSpeechUpdate(segment: previous, finalized: true, directLine: directLine(for: key))]
    }

    /// Only advance past a disputed cut once there is evidence on both sides. Waiting
    /// leaves one stable draft; regrouping extends it to include the lagging stream.
    private enum Alignment {
        case matched
        case wait
        case regroup(sourceAhead: Bool)
        case resume(TranscriptSegment, source: String, target: String, together: Bool)
    }

    private func alignment(_ source: String, _ target: String, ending: Bool,
                           bothAdvanced: Bool, delayed: Bool) -> Alignment {
        guard source.contains(where: Self.isWord), target.contains(where: Self.isWord) else { return .matched }
        let left = Self.sentences(in: source), right = Self.sentences(in: target)
        let balanced = left.count == right.count
        let group: Alignment = left.complete && right.complete ? .regroup(sourceAhead: left.count > right.count) : .wait
        guard let boundary = directProgress.unmatched, let translation = boundary.line.translation else {
            return balanced ? .matched : group
        }
        let earlier = boundary.line
        if balanced {
            // A numeric tie in the middle of streaming can disappear on the next packet.
            return ending || (delayed && earlier.end == end) ? .matched : .wait
        }
        let moreSource = source.dropFirst(earlier.text.count)
        let moreTarget = target.dropFirst(translation.count)
        let addedInput = moreSource.contains(where: Self.isWord)
        let addedOutput = moreTarget.contains(where: Self.isWord)
        if addedInput != addedOutput, boundary.sourceAhead == addedOutput {
            // The lagging side moved but still did not match. Keep this span together.
            return group
        }
        // A subsequent pair may arrive together or in separate packets for the same
        // capture interval. Otherwise wait for the turn boundary or the final drain.
        let together = bothAdvanced || (earlier.end < end && lines[directKey]?.end == end)
        guard addedInput, addedOutput,
              Self.sentences(in: moreSource).count == Self.sentences(in: moreTarget).count else { return .wait }
        // If one side continued after an apparently complete pair, the disputed
        // cut could be inside that pair. Absorb the first new span before resuming.
        if boundary.followsPair { return group }
        guard ending || together else { return .wait }
        return .resume(earlier, source: String(moreSource), target: String(moreTarget), together: together)
    }

    /// Until the two streams agree on a cut, keep the bilingual range on its original
    /// ID. Never make the app commit a guessed prefix just because the source is ahead.
    private mutating func appendDirect(input: String?, output: String?, ending: Bool = false) -> [CloudSpeechUpdate] {
        guard input?.isEmpty == false || output?.isEmpty == false || (ending && directProgress.unmatched != nil) else { return [] }
        let now = ContinuousClock.now
        let inputWords = input?.contains(where: Self.isWord) == true
        let outputWords = output?.contains(where: Self.isWord) == true
        let delayed = lastText.duration(to: now) >= directSegmentGap
        if directTextConfirmed {
            guard inputWords || outputWords else { return [] }
            windowStart = lines[directKey]?.end ?? end
            sequence += 1
        } else if directProgress.unmatched == nil, let line = lines[directKey], inputWords,
                  let translation = line.translation, translation.contains(where: Self.isWord),
                  !Self.pendingNumber(in: translation), !Self.hasAnotherSentence(translation),
                  delayed || ((outputWords || directProgress.arrivedTogether(line.id)) && Self.sentenceEnd(in: translation) != nil),
                  let stop = Self.sentenceEnd(in: line.text), !line.text[stop...].contains(where: Self.isWord) {
            // A joint packet or a pause can break a complete pair. With independent
            // deltas even a second complete source sentence can belong to the first output.
            sequence += 1; windowStart = delayed ? end : line.end
            directProgress.resetEvidence()
        }
        if input != nil || output != nil { lastText = now }
        if inputWords { directProgress.inputSeen = true }
        if outputWords { directProgress.outputSeen = true; directProgress.outputEnded = false }
        var source = (lines[directKey]?.text ?? "") + (input ?? "")
        var target = (lines[directKey]?.translation ?? "") + (output ?? "")
        var changes: [CloudSpeechUpdate] = []
        var jointRange = inputWords && outputWords
        switch alignment(source, target, ending: ending, bothAdvanced: jointRange, delayed: delayed) {
        case .wait:
            return [emit(directKey, text: source, translation: target, range: (windowStart, end))]
        case .regroup(let sourceAhead):
            let change = emit(directKey, text: source, translation: target, range: (windowStart, end))
            directProgress.unmatched = .init(line: change.segment, sourceAhead: sourceAhead,
                                              followsPair: directProgress.lastPair?.id == change.segment.id)
            directProgress.lastPair = nil
            return [change]
        case .matched:
            directProgress.unmatched = nil
        case .resume(let earlier, let nextSource, let nextTarget, let together):
            // Restore the grouped line on its original ID. Start the suffix on a fresh ID.
            jointRange = together
            if lines[directKey] != earlier {
                changes.append(emit(directKey, text: earlier.text, translation: earlier.translation, range: (earlier.start, earlier.end)))
            }
            windowStart = earlier.end; sequence += 1
            source = nextSource; target = nextTarget
            directProgress.unmatched = nil
        }
        while let (left, right) = Self.bilingualCut(source, target) {
            let original = String(source[..<left]), translation = String(target[..<right])
            if let line = lines[directKey], line.text == original, line.translation == translation {
                windowStart = line.end
            } else {
                // Several sentences may arrive in a single packet. Times, as for every direct line,
                // are estimates. Apportion the remaining interval by the spoken text.
                let boundary = windowStart + (end - windowStart) * Double(original.count) / Double(source.count)
                changes.append(emit(directKey, text: original, translation: translation, range: (windowStart, boundary)))
                windowStart = boundary
            }
            sequence += 1
            source = String(source[left...]); target = String(target[right...])
        }
        let translation = target.allSatisfy(\.isWhitespace) ? nil : target
        changes.append(emit(directKey, text: source, translation: translation, range: (windowStart, end)))
        if let line = changes.last?.segment, Self.sentences(in: source).complete, Self.sentences(in: target).complete {
            directProgress.lastPair = (line.id, jointRange)
        }
        return changes
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// A long delay is not evidence that the digits after a decimal separator have arrived.
    private static func pendingNumber(in value: String) -> Bool {
        guard let last = value.last else { return false }
        return last.isNumber || (".,٫".contains(last) && value.dropLast().last?.isNumber == true)
    }

    /// Count the open sentence too. Two source sentences and just one translation may
    /// mean either a merge or a delay. A single comma/decimal is never a cut.
    private static func sentences(in text: some StringProtocol) -> (count: Int, complete: Bool) {
        var rest = text[...], count = 0
        while let stop = sentenceEnd(in: rest) {
            count += 1
            rest = rest[stop...]
        }
        let open = rest.contains(where: isWord)
        return (count + (open ? 1 : 0), count > 0 && !open)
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

    private static func bilingualCut(_ source: String, _ target: String) -> (String.Index, String.Index)? {
        guard source.contains(where: isWord), target.contains(where: isWord) else { return nil }
        if let left = sentenceEnd(in: source) {
            guard source[left...].contains(where: isWord) else { return nil }
            if let right = sentenceEnd(in: target) { return (left, right) }
        }
        // An unpunctuated dictation can last minutes. Bound by text, not capture time (which
        // includes silence). Leave a tail on both sides and wait for more than a token of translation.
        let a = source.count, b = target.count
        guard max(a, b) > 240, min(a, b) >= 24 else { return nil }
        let share = 180 / Double(max(a, b))
        guard let left = wordBreak(in: source, share: share), let right = wordBreak(in: target, share: share) else { return nil }
        return (left, right)
    }

    private static func wordBreak(in value: String, share: Double) -> String.Index? {
        let limit = value.index(value.startIndex, offsetBy: Int(Double(value.count) * share))
        let words = NLTokenizer(unit: .word)
        words.string = value
        var cut: String.Index?
        words.enumerateTokens(in: value.startIndex..<value.endIndex) { range, _ in
            if range.lowerBound >= limit, value[..<range.lowerBound].contains(where: isWord) {
                cut = range.lowerBound
                return false
            }
            return true
        }
        return cut
    }

    private mutating func invalid() -> [CloudSpeechUpdate] {
        failure = AppError("The API returned an invalid response."); return []
    }
}

extension TranscriptSegment {
    /// A continuous draft can span many sentences before its two streams settle.
    /// Wrap each side independently, without manufacturing segment IDs or changing
    /// the stored text. The caption panel needs only the trailing sentences.
    public func liveParagraphs(_ value: String, limit: Int? = nil) -> String {
        guard estimated, translationIsProvisional == true, recoveredTranslation != nil else { return value }
        var lines: [Substring] = []
        var rest = value[...]
        while let end = CloudSpeechState.sentenceEnd(in: rest) {
            lines.append(rest[..<end])
            rest = rest[end...]
        }
        if !rest.allSatisfy(\.isWhitespace) { lines.append(rest) }
        guard lines.count > 1 else { return value }
        return lines.suffix(max(1, limit ?? lines.count))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
    }
}
