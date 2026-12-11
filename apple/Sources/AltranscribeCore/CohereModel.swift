import Foundation

/// Cohere Transcribe 2.0, the 2B model, as the 8-bit MLX conversion by mlx-community. Apache 2.0.
public enum CohereModel {
    public static let id = "cohere-transcribe-2.0-8bit"
    public static let title = "Cohere Transcribe 2.0"
    public static let modelCard = URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-2.0")!
    public static let pinned = PinnedModel(id: id, name: title, repository: "mlx-community/cohere-transcribe-2.0-8bit",
        revision: "062c60e1cbad7fdb2591235b569fb8ba6b709f8b", files: [
            .init(name: "model.safetensors", bytes: 2567665059, sha256: "e9b0b6e871d69f3a79567a335775d1db33cf88c5cfec6f90f2f0f2bdb43f8571"),
            .init(name: "config.json", bytes: 2424, sha256: "9f549dacb6e740d85d5ff8900cd0fc68d8388a8265a18f78f19a1a20018370ed"),
            .init(name: "processor_config.json", bytes: 1187, sha256: "c6b8badb39b4621af0348edf9c2fca088ff178d8b6e664933c5023ced493b773"),
            .init(name: "tokenizer.json", bytes: 1816684, sha256: "e1d0e811976d86979b8d4320d26b52c626b45588b1d9bb39846613bdb054fee5"),
            .init(name: "tokenizer_config.json", bytes: 4238, sha256: "9acb489676f6933e83f121cb0974d1f055b283dca5b7bf7c99cc647c7942abc3"),
            .init(name: "special_tokens_map.json", bytes: 4086, sha256: "d385b32b139031cd70ae6d5010b6ad47803e4e5e672418a8e2a10353eddb09bf")
        ])
    /// The languages the model was trained on. It finds out by itself which one is spoken when none is given.
    public static let languages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
}

/// Cuts a file into the longest pieces the model takes, 35 seconds, at the quietest tenth of a second
/// in the last five. The decoder's own chunks end wherever the clock says, in the middle of words.
struct QuietSplitter {
    static let longest = 35 * 16_000, search = 5 * 16_000, window = 1_600
    private var pending: [Float] = []
    private var start = 0.0

    mutating func append(_ chunk: AudioChunk) -> [AudioChunk] {
        var pieces: [AudioChunk] = []
        // A media edit can jump forward in time. The audio on either side of it is not one piece.
        if !pending.isEmpty, abs(start + Double(pending.count) / 16_000 - chunk.start) > 0.02 { pieces += flush() }
        if pending.isEmpty { start = chunk.start }
        pending += chunk.samples
        while pending.count > Self.longest { pieces.append(take(quietestCut())) }
        return pieces
    }
    mutating func flush() -> [AudioChunk] { pending.isEmpty ? [] : [take(pending.count)] }

    private mutating func take(_ count: Int) -> AudioChunk {
        let piece = AudioChunk(samples: Array(pending.prefix(count)), start: start)
        pending.removeFirst(count); start += Double(count) / 16_000
        return piece
    }
    private func quietestCut() -> Int {
        var cut = Self.longest, lowest = Float.infinity
        for from in stride(from: Self.longest - Self.search, to: Self.longest, by: Self.window) {
            let energy = pending[from ..< from + Self.window].reduce(Float.zero) { $0 + $1 * $1 }
            if energy < lowest { lowest = energy; cut = from + Self.window / 2 }
        }
        return cut
    }
}
