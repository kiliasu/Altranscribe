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
    var directInputSeen = false, directOutputSeen = false
    var directPairAvailable: Bool {
        guard let tail = lines[directKey], generationComplete || (directInputSeen && directOutputSeen) else { return false }
        return tail.text.contains(where: Self.isWord) && tail.translation?.contains(where: Self.isWord) == true
    }
    var directTailConfirmed: Bool {
        guard direct, failure == nil else { return false }
        if provider == .compatible { return closed }
        guard !awaitingOutput else { return false }
        return lines.isEmpty ? !hasVoice : generationComplete && directPairAvailable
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
            if direct {
                generationComplete = false
                // Even the first completion signal for the preceding phrase may arrive
                // after speech resumes. Require new evidence on both sides of the gap.
                if resumed { directInputSeen = false; directOutputSeen = false }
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
        if direct {
            updates = appendDirect(input: input, output: output)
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
        }
        if content["generationComplete"] as? Bool == true || content["turnComplete"] as? Bool == true {
            // A late second completion signal cannot confirm new voice. Both sides must have
            // advanced since the previous confirmation, even if they share one growing line.
            if !direct || directPairAvailable {
                awaitingOutput = false; generationComplete = true
                directInputSeen = false; directOutputSeen = false
            }
            // A turn's text answers one activity; a second signal for the same turn does not.
            if turnHasText { unansweredActivities = max(0, unansweredActivities - 1) }
            turnHasText = false
        }
        if content["interrupted"] as? Bool == true { failure = AppError("Cloud speech ended before all audio was confirmed. The received text was retained.") }
        // modelTurn audio is deliberately ignored. This application never plays cloud output.
        return updates
    }

    /// Both streams are deltas. Keep the tail on one ID until there is a bilingual prefix to leave
    /// behind. In particular, if the speaker has already begun B when A's translation arrives, revise
    /// A's existing ID down to A, then move the remainder to B once. Only protocol confirmation
    /// can settle the tail. Neither a pause nor a transport close is an acknowledgement.
    private mutating func appendDirect(input: String?, output: String?) -> [CloudSpeechUpdate] {
        guard input?.isEmpty == false || output?.isEmpty == false else { return [] }
        let now = ContinuousClock.now
        if let line = lines[directKey], lastText.duration(to: now) >= directSegmentGap,
           input?.contains(where: Self.isWord) == true, let translation = line.translation,
           translation.contains(where: Self.isWord), !Self.hasAnotherSentence(translation),
           !Self.pendingNumber(in: translation),
           let stop = Self.sentenceEnd(in: line.text), !line.text[stop...].contains(where: Self.isWord) {
            // Some translations omit terminal punctuation. Only a new input after a pause can
            // advance such a line; a late output-only delta still belongs to it.
            sequence += 1; windowStart = end
        }
        lastText = now
        if input?.allSatisfy(\.isWhitespace) == false { directInputSeen = true; generationComplete = false }
        if output?.allSatisfy(\.isWhitespace) == false { directOutputSeen = true; generationComplete = false }
        var source = (lines[directKey]?.text ?? "") + (input ?? "")
        var target = (lines[directKey]?.translation ?? "") + (output ?? "")
        var changes: [CloudSpeechUpdate] = []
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
        return changes
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// A long delay is not evidence that the digits after a decimal separator have arrived.
    private static func pendingNumber(in value: String) -> Bool {
        guard let last = value.last else { return false }
        return last.isNumber || (".,٫".contains(last) && value.dropLast().last?.isNumber == true)
    }

    private static func hasAnotherSentence(_ value: String) -> Bool {
        guard let stop = sentenceEnd(in: value) else { return false }
        return value[stop...].contains(where: isWord)
    }

    private static func sentenceEnd(in value: String) -> String.Index? {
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
