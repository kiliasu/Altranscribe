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
        // Say so before gigabytes arrive, not when the disk is full. A tenth more leaves room for the rest of the Mac.
        if let free = try? models.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < bytes + bytes / 10 {
            throw AppError("%@ needs %@ of free space, and %@ is available.", name, Localization.byteCount(bytes), Localization.byteCount(free))
        }
        let total = Double(max(1, bytes))
        var finished: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.name)")!
            let earlier = finished
            var received: (@Sendable (Int64) -> Void)?
            if let progress { received = { bytes in progress(min(1, Double(earlier + bytes) / total)) } }
            let temporary: URL, response: URLResponse
            do { (temporary, response) = try await FileDownload.fetch(url, expected: file.bytes, received: received) }
            catch {
                if Task.isCancelled { throw CancellationError() }
                throw Self.failure(error, name: name)
            }
            finished += file.bytes
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw AppError("%@ could not be downloaded (HTTP %@). Try again later.", name, String(status))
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

    /// Why a download stopped, in the words of what the person can do about it.
    static func failure(_ error: Error, name: String) -> AppError {
        let network: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                                           .dnsLookupFailed, .timedOut, .secureConnectionFailed, .dataNotAllowed, .internationalRoamingOff]
        if let error = error as? URLError, network.contains(error.code) {
            return AppError("%@ could not be downloaded. Check the network connection and try again.", name)
        }
        let nsError = error as NSError
        let full = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
            || (nsError.underlyingErrors.contains { ($0 as NSError).domain == NSPOSIXErrorDomain && ($0 as NSError).code == Int(ENOSPC) })
        if full { return AppError("There is not enough free space to download %@.", name) }
        return AppError("%@ model download failed. Please try again.", name)
    }
}
