import Foundation

public struct NemotronModel: Identifiable, Sendable {
    public typealias File = PinnedModel.File
    public let id: String
    public let title: String
    public let repository: String
    public let revision: String
    public let multilingual: Bool
    public let files: [File]
    /// The model's name in lists that already say the engine.
    public var shortTitle: String { multilingual ? L("Multilingual") : L("English") }
    public var bytes: Int64 { pinned.bytes }
    private var pinned: PinnedModel {
        PinnedModel(id: id, name: "Nemotron", repository: repository, revision: revision, files: files)
    }
    public var modelCard: URL {
        URL(string: "https://huggingface.co/nvidia/" + (multilingual ? "nemotron-3.5-asr-streaming-0.6b" : "nemotron-speech-streaming-en-0.6b"))!
    }

    // The same immutable ONNX exports and hashes as the dev branch's model catalog.
    public static let catalog = [
        NemotronModel(id: "nemotron-en-0.6b", title: "Nemotron Streaming · English (0.6B)",
            repository: "csukuangfj2/sherpa-onnx-nemotron-speech-streaming-en-0.6b-560ms-int8-2026-04-25",
            revision: "52056fdc070914a48dcd68b31b44d6a6f5b85902", multilingual: false, files: [
                File(name: "encoder.int8.onnx", bytes: 652916849, sha256: "7d932213491ad355c6e5576705dc3494731a52af87d7a1b954559340147909d8"),
                File(name: "decoder.int8.onnx", bytes: 7257753, sha256: "0be9702c2f427a2b6bb241d298e0d3836a558de1f5b9fd3018f1cce6e2b3fa98"),
                File(name: "joiner.int8.onnx", bytes: 1735862, sha256: "a35eac38a22ebceb04d230ed7afe0d68f446ba6914a036b97f14fece95967e23"),
                File(name: "tokens.txt", bytes: 8952, sha256: "dc0b4584ab2e4ddbf888425c076c61b736e7356a015250db7d307e6f1a8188ff")
            ]),
        NemotronModel(id: "nemotron-3.5-0.6b", title: "Nemotron 3.5 Streaming · Multilingual (0.6B)",
            repository: "csukuangfj2/sherpa-onnx-nemotron-3.5-asr-streaming-0.6b-560ms-int8-2026-06-11",
            revision: "ab43d895f5985b1bbab8b6eac8607fcdc05343f3", multilingual: true, files: [
                File(name: "encoder.int8.onnx", bytes: 657601403, sha256: "012e9321373af99021415e0b0eb3ec827b4be3153be6f30d9b448fe65e896e68"),
                File(name: "decoder.int8.onnx", bytes: 14978075, sha256: "19f9c98fc6d0a2c33a65a43b36fdb2e914c26c0aa9764be3aebc502a1e982fb0"),
                File(name: "joiner.int8.onnx", bytes: 9504438, sha256: "4101c7c679a0bc30483794b27a059e34e79232aa2068d78d51231a22c8b0d7ce"),
                File(name: "tokens.txt", bytes: 131440, sha256: "729cc103155bafa785f9cd45746cd41cabe97eab7182fc04d594129587958f8a")
            ])
    ]

    public func directory(in models: URL) -> URL { pinned.directory(in: models) }
    public func isInstalled(in models: URL) -> Bool { pinned.isInstalled(in: models) }
    public func isComplete(at directory: URL) -> Bool { pinned.isComplete(at: directory) }

    /// `progress` receives the part of the model's files that has arrived, from 0 to 1.
    public func download(to models: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        try await pinned.download(to: models, progress: progress)
    }
}
