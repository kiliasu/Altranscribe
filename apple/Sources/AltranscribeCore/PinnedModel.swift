import CryptoKit
import Foundation

/// A model made of several files at one immutable revision on Hugging Face, each with the size and
/// checksum it must have.
public struct PinnedModel: Sendable {
    public struct File: Sendable {
        public let name: String
        public let bytes: Int64
        public let sha256: String
    }
    public let id: String
    /// The model's name in messages.
    public let name: String
    public let repository: String
    public let revision: String
    public let files: [File]
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    public func directory(in models: URL) -> URL { models.appendingPathComponent(id, isDirectory: true) }
    public func isInstalled(in models: URL) -> Bool { isComplete(at: directory(in: models)) }
    public func isComplete(at directory: URL) -> Bool {
        files.allSatisfy {
            let size = try? directory.appendingPathComponent($0.name).resourceValues(forKeys: [.fileSizeKey]).fileSize
            return size.map(Int64.init) == $0.bytes
        }
    }

    /// `progress` receives the part of the model's files that has arrived, from 0 to 1.
    public func download(to models: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let target = directory(in: models)
        if isComplete(at: target) { return target }
        let staging = models.appendingPathComponent(".\(id)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let total = Double(max(1, bytes))
        var finished: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.name)")!
            let earlier = finished
            var received: (@Sendable (Int64) -> Void)?
            if let progress { received = { bytes in progress(min(1, Double(earlier + bytes) / total)) } }
            let (temporary, response) = try await FileDownload.fetch(url, expected: file.bytes, received: received)
            finished += file.bytes
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw AppError("%@ model download failed. Please try again.", name)
            }
            let hash = try await Task.detached {
                let input = try FileHandle(forReadingFrom: temporary)
                defer { try? input.close() }
                var hash = SHA256()
                while let data = try input.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
                return hash.finalize().map { String(format: "%02x", $0) }.joined()
            }.value
            try Task.checkCancellation()
            guard hash == file.sha256 else {
                throw AppError("%@ model checksum failed. The download was not installed.", name)
            }
            try FileManager.default.moveItem(at: temporary, to: staging.appendingPathComponent(file.name))
        }
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: staging, to: target)
        return target
    }
}
