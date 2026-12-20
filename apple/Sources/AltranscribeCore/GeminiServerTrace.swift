#if DEBUG
import Darwin
import Foundation
import os

/// One deliberately armed Gemini translation recording per Debug process.
/// The raw, inbound-only file is private: it can contain synthesized audio,
/// transcript text and server-issued resumption handles. Never share it.
final class GeminiServerTrace {
    private static let claimed = OSAllocatedUnfairLock(initialState: false)

    static func take(for settings: AppSettings) -> GeminiServerTrace? {
        guard settings.speechProvider == .gemini, settings.usesDirectSpeechTranslation,
              let value = getenv("ALTRANSCRIBE_GEMINI_SERVER_TRACE"),
              let path = String(validatingCString: value), path.hasPrefix("/"), path.hasSuffix(".jsonl"),
              claimed.withLock({ used in
                  guard !used else { return false }
                  used = true
                  return true
              }) else { return nil }
        return GeminiServerTrace(file: URL(fileURLWithPath: path))
    }

    private let queue = DispatchQueue(label: "GeminiServerTrace", qos: .utility)
    private let slots = DispatchSemaphore(value: 64)
    private let output: FileHandle
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private let origin = ContinuousClock.now
    private var sockets: [UUID: Int] = [:]
    private var sequence = 0
    private var closed = false

    /// Replays must stay in the same private scratch area as their inputs.
    static func privateFolder(containing file: URL) -> URL? {
        // Do not follow the destination, overwrite previous runs or let
        // untrusted users rename a file in its enclosing directory.
        let folder = file.deletingLastPathComponent().resolvingSymlinksInPath()
        guard (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return nil }
        var ancestor = folder
        while ancestor.path != "/" {
            guard ancestor.lastPathComponent != ".git",
                  !FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) else { return nil }
            ancestor.deleteLastPathComponent()
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return folder
    }

    init?(file: URL) {
        guard let folder = Self.privateFolder(containing: file) else { return nil }
        let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { Darwin.close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { return nil }
        let fd = openat(parent, file.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Called from the session actor, before decoding even an ignored packet.
    /// Bound outstanding writes. A slow or failed disk ends only diagnostics.
    func append(_ data: Data, from id: UUID, state: CloudSpeechState, at now: ContinuousClock.Instant, excluding key: String) {
        guard !closed else { return }
        guard !failed.withLock({ $0 }), key.isEmpty || data.range(of: Data(key.utf8)) == nil,
              slots.wait(timeout: .now()) == .success else {
            // The audio path must never wait for the diagnostic queue.
            failed.withLock { $0 = true }
            return
        }
        sequence += 1
        let connection = sockets[id] ?? sockets.count + 1
        sockets[id] = connection
        func microseconds(since start: ContinuousClock.Instant) -> Int64 {
            let elapsed = start.duration(to: now).components
            return elapsed.seconds * 1_000_000 + elapsed.attoseconds / 1_000_000_000_000
        }
        let frame = Frame(seq: sequence, elapsedUs: microseconds(since: origin),
                          audioMs: Int((state.end * 1000).rounded()), connection: connection,
                          audioAgeUs: state.finishing ? microseconds(since: state.lastAudio) : nil,
                          originMs: state.first.map { Int(($0 * 1000).rounded()) },
                          draining: state.finishing, resumed: state.directProgress.resumedSinceText,
                          awaitingOutput: state.awaitingOutput, payloadBase64: data)
        queue.async { [output, slots, failed] in
            defer { slots.signal() }
            guard !failed.withLock({ $0 }) else { return }
            do {
                var bytes = try JSONEncoder().encode(frame)
                bytes.append(10)
                try output.write(contentsOf: bytes)
            } catch { failed.withLock { $0 = true } }
        }
    }

    private struct Frame: Encodable {
        let seq: Int
        let elapsedUs: Int64
        let audioMs, connection: Int
        let audioAgeUs: Int64?
        let originMs: Int?
        let draining, resumed, awaitingOutput: Bool
        let payloadBase64: Data
    }

    func close() {
        guard !closed else { return }
        closed = true
        queue.sync { [output] in
            try? output.synchronize()
            try? output.close()
        }
    }

    deinit { close() }
}
#endif
