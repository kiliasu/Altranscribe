import AltranscribeCore

/// Cuts a file's audio into parts at its quietest moments, so no word is cut in two: each part ends at the stillest
/// tenth of a second within a window around the length it aims for.
struct SilenceCutter {
    private static let rate = 16_000
    private static let frame = rate / 10
    /// The length a part aims for, and how far either side of it the cut may move to find a pause.
    private let target: Int
    private let window: Int
    private var buffer: [Float] = []
    private var start: Double?

    init(seconds: Double, leeway: Double) {
        target = Int(seconds * Double(Self.rate))
        window = Int(leeway * Double(Self.rate))
    }

    /// Takes in the next stretch of audio and returns the parts that are complete.
    mutating func push(_ chunk: AudioChunk) -> [AudioChunk] {
        if start == nil { start = chunk.start }
        buffer.append(contentsOf: chunk.samples)
        var parts: [AudioChunk] = []
        while buffer.count >= target + window {
            let cut = quietest(from: target - window, to: target + window)
            parts.append(take(cut))
        }
        return parts
    }

    /// What is left at the end of the file.
    mutating func flush() -> AudioChunk? {
        buffer.isEmpty ? nil : take(buffer.count)
    }

    private mutating func take(_ count: Int) -> AudioChunk {
        let part = AudioChunk(samples: Array(buffer[0..<count]), start: start ?? 0)
        buffer.removeFirst(count)
        start = (start ?? 0) + Double(count) / Double(Self.rate)
        return part
    }

    /// The start of the quietest frame between two positions, on frame boundaries.
    private func quietest(from lower: Int, to upper: Int) -> Int {
        var best = upper, quietest = Float.greatestFiniteMagnitude
        var position = max(Self.frame, lower - lower % Self.frame)
        while position + Self.frame <= min(upper, buffer.count) {
            var energy: Float = 0
            for index in position..<(position + Self.frame) { energy += buffer[index] * buffer[index] }
            if energy < quietest { quietest = energy; best = position + Self.frame / 2 }
            position += Self.frame
        }
        return min(best, buffer.count)
    }
}
