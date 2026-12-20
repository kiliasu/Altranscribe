import Foundation
import AltranscribeCore

/// What a live session heard while it had no connection: the audio of each stretch, kept on disk next to the
/// transcript until it is transcribed from the recording with the file model.
actor OfflineGaps {
    struct Gap: Codable, Equatable, Sendable {
        var start: Double
        var end: Double
        var file: String
    }

    private let folder: URL
    private var open: (start: Double, end: Double, handle: FileHandle, file: String)?
    private(set) var gaps: [Gap] = []

    init(folder: URL) {
        self.folder = folder
        gaps = (try? JSONDecoder().decode([Gap].self, from: Data(contentsOf: folder.appendingPathComponent("gaps.json")))) ?? []
    }

    /// The folder a transcript's missing audio is kept in.
    static func folder(for id: UUID, paths: AppPaths) -> URL {
        paths.root.appendingPathComponent("Gaps", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    var isEmpty: Bool { gaps.isEmpty && open == nil }

    /// Keeps a chunk heard without a connection, as 16 kHz 32-bit float samples.
    func append(_ chunk: AudioChunk) throws {
        if open == nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = String(format: "%.2f.pcm", chunk.start)
            let url = folder.appendingPathComponent(file)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            open = (chunk.start, chunk.start, try FileHandle(forWritingTo: url), file)
        }
        guard var current = open else { return }
        let data = chunk.samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try current.handle.write(contentsOf: data)
        current.end = chunk.start + chunk.duration
        open = current
    }

    /// Ends the stretch being kept, once the connection is back or the session is over.
    @discardableResult func close() -> Gap? {
        guard let current = open else { return nil }
        try? current.handle.close()
        open = nil
        let gap = Gap(start: current.start, end: current.end, file: current.file)
        guard gap.end > gap.start else {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(gap.file))
            return nil
        }
        gaps.append(gap)
        save()
        return gap
    }

    func samples(of gap: Gap) throws -> [Float] {
        let data = try Data(contentsOf: folder.appendingPathComponent(gap.file))
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// A stretch that has been transcribed: its audio goes.
    func remove(_ gap: Gap) {
        gaps.removeAll { $0 == gap }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(gap.file))
        save()
    }

    /// Everything kept for this transcript goes, as when the transcript is deleted.
    func discard() {
        if let current = open { try? current.handle.close() }
        open = nil
        gaps = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func save() {
        if gaps.isEmpty {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("gaps.json"))
            if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: folder)
            }
            return
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(gaps).write(to: folder.appendingPathComponent("gaps.json"), options: .atomic)
    }
}

extension AppError {
    /// Whether another connection may get past this failure: the network went away or the connection was lost,
    /// as opposed to a key or model the service refused.
    var isNetworkFailure: Bool {
        [
            "This Mac went offline. The received text was retained.",
            "This Mac is not connected to the internet. Check the network and try again.",
            "The cloud speech connection was lost. The received text was retained.",
            "Could not connect to the cloud speech service. Check the network and try again.",
            "The cloud speech connection did not become ready.",
            "The cloud speech session could not be renewed before expiry. The received text was retained.",
        ].contains(message.key)
    }
}
