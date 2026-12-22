#if canImport(MLXAudioSTT)
import Foundation
import MLX
import MLXAudioSTT

/// MLX arrays and modules are not Sendable. The actor below is the only user of this one.
private final class CohereHandle: @unchecked Sendable {
    let model: CohereTranscribe2Model
    init(_ model: CohereTranscribe2Model) { self.model = model }

    static func load(_ directory: URL) async throws -> CohereHandle {
        CohereHandle(try await CohereTranscribe2Model.fromModelDirectory(directory))
    }
}

/// Cohere Transcribe 2.0 on the Mac's GPU through MLX. It transcribes files, a passage at a time, and
/// has no streaming mode for live audio.
public actor NativeCohere {
    private var handle: CohereHandle?
    private var language = "auto"
    private var splitter = QuietSplitter()
    public init() {}

    public func load(directory: URL, language: String) async throws {
        try Task.checkCancellation()
        guard CohereModel.pinned.isComplete(at: directory) else {
            throw AppError("Download Cohere Transcribe in Settings first.")
        }
        handle = nil
        do {
            // Without a handler MLX ends the process on errors such as a missing shader library.
            handle = try await withError { try await CohereHandle.load(directory) }
        } catch is CancellationError { throw CancellationError() }
        catch { throw AppError("Could not load Cohere Transcribe. Download the model again and retry.") }
        self.language = CohereModel.languages.contains(language) ? language : "auto"
        beginStream()
        try Task.checkCancellation()
    }

    /// Starts a new file.
    public func beginStream() { splitter = QuietSplitter() }

    /// The lines of every passage that is complete with this chunk; the rest waits for the next one.
    public func accept(_ chunk: AudioChunk) throws -> [TranscriptSegment] {
        splitter.append(chunk)
        var lines: [TranscriptSegment] = []
        while let piece = splitter.next() { lines += try transcribe(piece) }
        return lines
    }
    /// The lines of what is left at the end of the file.
    public func finish() throws -> [TranscriptSegment] {
        var lines: [TranscriptSegment] = []
        while let piece = splitter.next() { lines += try transcribe(piece) }
        for piece in splitter.flush() { lines += try transcribe(piece) }
        return lines
    }

    private func transcribe(_ piece: QuietSplitter.Piece) throws -> [TranscriptSegment] {
        let lines = try transcribe(piece.audio)
        guard piece.continues, let carry = SentenceCarry.split(lines, of: piece.audio) else { return lines }
        let offset = min(piece.audio.samples.count, max(0, Int(((carry.from - piece.audio.start) * 16_000).rounded(.down))))
        splitter.giveBack(AudioChunk(samples: Array(piece.audio.samples[offset...]),
                                     start: piece.audio.start + Double(offset) / 16_000))
        return carry.kept
    }

    private func transcribe(_ piece: AudioChunk) throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        guard let handle else { throw AppError("The local model is not loaded.") }
        // Avoid generating text for digital silence without filtering actual words.
        let energy = piece.samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(max(1, piece.samples.count))
        guard energy >= 0.00000001 else { return [] }
        let parameters = STTGenerateParameters(maxTokens: 1024, temperature: 0, language: language)
        func generate(timed: Bool) throws -> (text: String, words: [TimedText.Word]) {
            let output = try withError {
                try handle.model.generate(audio: MLXArray(piece.samples), generationParameters: parameters,
                                          options: CohereTranscribe2Options(wordTimestamps: timed))
            }
            let words = (output.segments ?? []).flatMap { $0["words"] as? [[String: Any]] ?? [] }.compactMap { word -> TimedText.Word? in
                guard let text = word["word"] as? String, let start = word["start"] as? Double, let end = word["end"] as? Double else { return nil }
                return TimedText.Word(text: text, start: piece.start + start, end: piece.start + end)
            }
            return (output.text, words)
        }
        do {
            let result: (text: String, words: [TimedText.Word])
            do { result = try generate(timed: true) }
            catch is STTError {
                // Some text cannot be aligned with its audio, such as more words than there is time for.
                // The text itself is still good; its times are estimated.
                result = try generate(timed: false)
            }
            return TimedText.lines(of: result.text, words: result.words, range: piece.start...(piece.start + piece.duration),
                                   loudness: Loudness(piece))
        } catch is CancellationError { throw CancellationError() }
        catch { throw AppError("Local transcription failed. Earlier text was retained.") }
    }

    public func unload() {
        guard handle != nil else { return }
        handle = nil; beginStream()
        Memory.clearCache()
    }
}
#endif
