import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Synchronization

extension TranscriptRecord {
    /// Only live sessions own their audio. A recovered unknown source falls back to .file,
    /// and a saved-recording flag alone must never authorize moving an imported original.
    public var hasManagedRecording: Bool {
        guard hasRecording == true, sourcePath == nil else { return false }
        switch source {
        case .microphone, .system: return true
        case .file: return false
        }
    }
}

public struct AppPaths: Sendable {
    public let root: URL
    public var records: URL { root.appendingPathComponent("Records", isDirectory: true) }
    public var models: URL { root.appendingPathComponent("Models", isDirectory: true) }
    public let recordings: URL
    /// Whether a deleted transcript and its recording go to the Trash, where a mistake can be undone.
    /// True for the person's own data in its usual place; a store somewhere else, as tests use, removes
    /// its files outright and leaves nothing behind in the Trash.
    public let trashesDeletedFiles: Bool
    public func recording(_ record: TranscriptRecord) -> URL {
        let legacy = root.appendingPathComponent("Recordings/\(record.id).m4a")
        guard let filename = record.recordingFilename else { return legacy }
        let folder = record.recordingDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? recordings
        let current = folder.appendingPathComponent(URL(fileURLWithPath: filename).lastPathComponent)
        let manager = FileManager.default
        // A migration persists the new name before moving the UUID file. If that file is
        // still here, a later arrival at the destination must not take over its association.
        if record.recordingDirectory == nil, manager.fileExists(atPath: legacy.path) { return legacy }
        if manager.fileExists(atPath: current.path) { return current }
        if let previous = record.recordingPreviousPath, manager.fileExists(atPath: previous) {
            return URL(fileURLWithPath: previous)
        }
        if record.recordingDirectory != nil, manager.fileExists(atPath: legacy.path) { return legacy }
        return current
    }
    public static func recordingFilename(for record: TranscriptRecord, title: String? = nil) -> String {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let clean = (title ?? record.title).components(separatedBy: invalid).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        var title = ""
        for character in clean {
            guard title.utf8.count + String(character).utf8.count <= 160 else { break }
            title.append(character)
        }
        if title.isEmpty { title = record.source.title }
        return "\(title) · \(date.string(from: record.createdAt)) \(record.id.uuidString.prefix(8)).m4a"
    }
    public var settings: URL { root.appendingPathComponent("settings.json") }
    public init(root: URL? = nil, recordings: URL? = nil, trashesDeletedFiles: Bool? = nil) {
        self.trashesDeletedFiles = trashesDeletedFiles ?? (root == nil)
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Altranscribe", isDirectory: true)
        self.recordings = recordings ?? (root.map { $0.appendingPathComponent("Recordings", isDirectory: true) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Altranscribe/Recordings", isDirectory: true))
    }
    public func prepare() throws {
        for url in [root, records, models] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }
}

public struct RecordStore: Sendable {
    public let paths: AppPaths
    private let moveToTrash: @Sendable (URL) throws -> URL?
    private let lastWrite = LastWrite()

    public init(paths: AppPaths = AppPaths()) {
        self.init(paths: paths) { file in
            var moved: NSURL?
            try FileManager.default.trashItem(at: file, resultingItemURL: &moved)
            return moved.map { $0 as URL }
        }
    }

    init(paths: AppPaths, moveToTrash: @escaping @Sendable (URL) throws -> URL?) {
        self.paths = paths
        self.moveToTrash = moveToTrash
    }

    private func file(for id: UUID) -> URL { paths.records.appendingPathComponent("\(id).json") }

    public func load() throws -> (records: [TranscriptRecord], unreadable: Int) {
        try paths.prepare()
        let files = try FileManager.default.contentsOfDirectory(at: paths.records, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        // Read side by side: a library of hundreds of long transcripts is there in a fraction of the time.
        let found = Mutex<(records: [TranscriptRecord], unreadable: Int)>(([], 0))
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            do {
                var record = try read(files[index])
                if record.status == .inProgress { record.status = .interrupted }
                found.withLock { $0.records.append(record) }
            } catch { found.withLock { $0.unreadable += 1 } }
        }
        let (records, unreadable) = found.withLock { ($0.records, $0.unreadable) }
        return (records.sorted { $0.createdAt > $1.createdAt }, unreadable)
    }
    /// A transcript kept outside the library — set aside to be recovered — read as the library reads its own.
    public func record(at file: URL) throws -> TranscriptRecord { try read(file) }
    /// A transcript as it is on disk. A file a strict reading refuses is read as far as it can be:
    /// one value this build does not know, or one damaged line, must not hide the whole transcript.
    private func read(_ file: URL) throws -> TranscriptRecord {
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(TranscriptRecord.self, from: data) }
        catch {
            guard let record = Salvage.record(data, file: file) else { throw error }
            return record
        }
    }
    /// Only the missing media duration belongs to this startup repair. In particular, a partially
    /// readable transcript is not an instruction to replace the original with its readable lines.
    public func restoreDuration(_ record: TranscriptRecord) throws {
        guard record.source == .file, let duration = record.recordingDuration,
              duration.isFinite, duration > 0 else { return }
        try fillMissing(.recordingDuration, with: duration, in: record)
    }

    private enum StartupField: String {
        case recordingDuration, recordingFilename

        /// The exact bytes inserted after the opening brace, including the separator.
        func insertion(_ value: Any) throws -> Data {
            let member = try JSONSerialization.data(withJSONObject: [rawValue: value])
            var addition = Data(member.dropFirst().dropLast())
            addition.append(UInt8(ascii: ","))
            return addition
        }
    }

    private func fillMissing(_ field: StartupField, with value: Any, in record: TranscriptRecord) throws {
        let key = field.rawValue
        let url = file(for: record.id)
        var data = try Data(contentsOf: url)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              !object.isEmpty,
              ((object["id"] as? String).flatMap(UUID.init(uuidString:)) ?? record.id) == record.id,
              object["sourcePath"] as? String == record.sourcePath else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        // A newer value may have arrived while the media was being inspected. Never replace it.
        if let existing = object[key], !(existing is NSNull) {
            guard (existing as? NSObject)?.isEqual(value) == true else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            return
        }
        if object[key] == nil, !data.contains(0), let opening = data.firstIndex(of: UInt8(ascii: "{")) {
            // Our encoder omits nil keys. Insert one JSON member into the validated UTF-8 object,
            // preserving even the original spelling and precision of unknown numeric values.
            data.insert(contentsOf: try field.insertion(value), at: data.index(after: opening))
        } else {
            // Explicit nulls and non-UTF-8 files need a rewrite. Keep the exact input as well.
            try keepOriginal(data, for: record.id)
            object[key] = value
            data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        }
        try write(data, to: url)
    }

    public func relocateRecording(_ record: inout TranscriptRecord) throws {
        // A chosen directory belongs to the recording, not to the app's current default.
        guard record.hasManagedRecording, record.recordingDirectory == nil else { return }
        let original = paths.recording(record)
        guard FileManager.default.fileExists(atPath: original.path) else { return }
        let filename = record.recordingFilename ?? AppPaths.recordingFilename(for: record)
        let target = paths.recordings.appendingPathComponent(URL(fileURLWithPath: filename).lastPathComponent)
        guard original != target else { return }
        // An occupied destination blocks both the initial migration and a retry after saving the name.
        guard !FileManager.default.fileExists(atPath: target.path) else { throw CocoaError(.fileWriteFileExists) }
        if record.recordingFilename == nil {
            // Persist the new name first. The resolver still finds the old file until the move succeeds.
            try fillMissing(.recordingFilename, with: filename, in: record)
            record.recordingFilename = filename
        }
        try FileManager.default.createDirectory(at: paths.recordings, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try FileManager.default.moveItem(at: original, to: target)
    }
    public func rename(_ record: TranscriptRecord, title: String, origin: TitleOrigin = .manual) throws -> TranscriptRecord {
        var updated = record
        updated.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.title.isEmpty else { return record }
        updated.titleOrigin = origin
        guard record.hasManagedRecording else { try save(updated); return updated }
        let manager = FileManager.default
        let original = paths.recording(record)
        guard manager.fileExists(atPath: original.path) else {
            // With its folder out of reach the audio may only be on a drive that is not connected, and
            // renaming now would leave the file behind under its old name. With the folder there and
            // the file gone, the audio was deleted or moved by hand: the transcript is all that is left
            // to rename, and it stops claiming a recording.
            guard manager.fileExists(atPath: original.deletingLastPathComponent().path) else {
                throw AppError("The recording is unavailable. Reconnect its drive before renaming.")
            }
            updated.hasRecording = nil
            try save(updated)
            return updated
        }
        updated.recordingDirectory = original.deletingLastPathComponent().path
        updated.recordingPreviousPath = nil
        let filename = AppPaths.recordingFilename(for: updated)
        updated.recordingFilename = filename
        let target = original.deletingLastPathComponent().appendingPathComponent(filename)
        if original == target { try save(updated); return updated }
        if manager.fileExists(atPath: target.path) {
            let first = try manager.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber
            let second = try manager.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
            guard let first, let second, first == second else { throw CocoaError(.fileWriteFileExists) }
        }
        // Persist both paths before moving. A crash at either side of the move must keep audio reachable.
        updated.recordingPreviousPath = original.path
        try save(updated)
        do { try manager.moveItem(at: original, to: target) }
        catch { try save(record); throw error }
        updated.recordingPreviousPath = nil
        // The pending metadata already resolves the new file if this optional cleanup cannot be written.
        try? save(updated)
        return updated
    }
    public func save(_ record: TranscriptRecord) throws {
        try paths.prepare()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = file(for: record.id)
        var snapshot = record.committedSnapshot
        snapshot.version = 2
        let data = try encoder.encode(snapshot)
        try protectBeforeRewrite(url, id: record.id, encoder: encoder)
        try write(data, to: url)
        let stamp = LastWrite.Stamp(url)
        lastWrite.stamps.withLock { $0[url] = stamp }
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Live snapshots can be written several times a second. Only check a file for unfamiliar data
    /// when it is not the snapshot we just wrote. Atomic replacement changes the file number.
    private final class LastWrite: Sendable {
        /// For each file, how it was when this store last wrote it.
        let stamps = Mutex<[URL: Stamp]>([:])
        struct Stamp: Equatable, Sendable {
            let file: URL
            let number, size: UInt64
            let modified: Date
            init?(_ url: URL) {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let number = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber,
                      let date = attributes[.modificationDate] as? Date else { return nil }
                self.file = url
                self.number = number.uint64Value
                self.size = size.uint64Value
                self.modified = date
            }
        }
    }

    private func protectBeforeRewrite(_ url: URL, id: UUID, encoder: JSONEncoder) throws {
        if let stamp = LastWrite.Stamp(url), lastWrite.stamps.withLock({ $0[url] == stamp }) { return }
        let original: Data
        do { original = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        // A strict decode alone is insufficient: Codable also accepts documents with extra fields.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let old = try? decoder.decode(TranscriptRecord.self, from: original), old.id == id, old.version == 2 {
            if try encoder.encode(old) == original { return }
            if try matchesStartupRepair(old, original: original, encoder: encoder) { return }
        }
        try keepOriginal(original, for: id)
    }

    /// A startup repair preserves the old JSON, so it is no longer in sorted order. Reproduce
    /// the insertion on a canonical snapshot without that field. The entire file must match,
    /// including any text or numbers the decoder might otherwise silently normalize or omit.
    private func matchesStartupRepair(_ record: TranscriptRecord, original: Data, encoder: JSONEncoder) throws -> Bool {
        var before = record
        let addition: Data
        if record.source == .file, let duration = record.recordingDuration, duration.isFinite, duration > 0 {
            before.recordingDuration = nil
            addition = try StartupField.recordingDuration.insertion(duration)
        } else if record.hasManagedRecording, record.recordingDirectory == nil, let name = record.recordingFilename {
            before.recordingFilename = nil
            addition = try StartupField.recordingFilename.insertion(name)
        } else {
            return false
        }
        guard original.dropFirst().starts(with: addition) else { return false }
        var expected = try encoder.encode(before)
        expected.insert(contentsOf: addition, at: expected.index(after: expected.startIndex))
        return expected == original
    }

    /// Store exact recovery copies outside the library listing. An edit cannot proceed if its
    /// original cannot be preserved. Deleting the transcript also removes its recovery copies.
    private func originals(for id: UUID) -> URL {
        paths.records.appendingPathComponent("Originals/\(id)", isDirectory: true)
    }

    /// For the transcript's recovery action. A failed backup may leave an empty directory.
    public func recoveryFolder(for id: UUID) -> URL? {
        let folder = originals(for: id)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
        ) else { return nil }
        for item in items where item.pathExtension == "json" {
            if (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return folder }
        }
        return nil
    }

    private func keepOriginal(_ data: Data, for id: UUID) throws {
        let folder = originals(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try write(data, to: folder.appendingPathComponent("\(digest).json"))
    }

    /// Removes a transcript and the recording saved with it. Returns where the files are in the Trash,
    /// which is nowhere when they were removed outright: in a store that keeps no Trash, or
    /// `permanently`, for a session that ended before it held anything worth getting back.
    @discardableResult public func delete(_ id: UUID, permanently: Bool = false) throws -> [URL] {
        let url = file(for: id)
        let record = try read(url)
        guard record.id == id else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        let manager = FileManager.default
        var files: [URL] = []
        if record.hasManagedRecording { files.append(paths.recording(record)) }
        files.append(originals(for: id))
        files = files.filter { manager.fileExists(atPath: $0.path) }
        files.append(url) // Keep the transcript in place until all of its companions have moved.
        guard paths.trashesDeletedFiles && !permanently else {
            for file in files { try manager.removeItem(at: file) }
            return []
        }

        var moved: [(original: URL, trash: URL?)] = []
        for file in files {
            do { moved.append((file, try moveToTrash(file))) }
            catch {
                // Never fall back to permanent removal. Undo earlier moves without overwriting
                // anything newly created at the original paths, and identify any manual recovery.
                var recover: [String] = []
                for item in moved.reversed() {
                    guard let trash = item.trash else {
                        recover.append(item.original.lastPathComponent)
                        continue
                    }
                    do { try manager.moveItem(at: trash, to: item.original) }
                    catch { recover.append(trash.lastPathComponent) }
                }
                if !recover.isEmpty {
                    throw AppError("Deletion stopped. Restore %@ from the Trash.", recover.joined(separator: ", "))
                }
                throw AppError("Could not move %@ to the Trash. Nothing was permanently deleted.", file.lastPathComponent)
            }
        }
        return moved.compactMap { $0.trash }
    }
    public func loadSettings() throws -> AppSettings {
        guard FileManager.default.fileExists(atPath: paths.settings.path) else { return AppSettings() }
        let data = try Data(contentsOf: paths.settings)
        do { return try JSONDecoder().decode(AppSettings.self, from: data) }
        catch {
            // One value this build cannot read, such as an engine a later build added, costs that
            // setting its default and nothing else.
            guard let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let base = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings()))) as? [String: Any],
                  let settings = Salvage.decode(AppSettings.self, stored, onto: base, with: JSONDecoder()) else { throw error }
            return settings
        }
    }
    public func saveSettings(_ settings: AppSettings) throws {
        try paths.prepare()
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] ?? [:]
        if let data = try? Data(contentsOf: paths.settings) {
            if let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                // Every build of the app shares this file. What this one does not know belongs to a
                // later one, and writing the file without it would reset that build's settings.
                let known = Set(Mirror(reflecting: settings).children.compactMap(\.label))
                for (key, value) in stored where !known.contains(key) { object[key] = value }
            } else {
                // Not settings at all. The app said the file would be kept when it could not read it.
                let stamp = DateFormatter()
                stamp.locale = Locale(identifier: "en_US_POSIX")
                stamp.dateFormat = "yyyyMMdd-HHmmss"
                let kept = paths.root.appendingPathComponent("settings.unreadable-\(stamp.string(from: .now)).json")
                try? FileManager.default.moveItem(at: paths.settings, to: kept)
            }
        }
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: paths.settings, options: .atomic)
    }
}

/// What a strict reading refuses, read as far as it can be.
enum Salvage {
    /// Adds each stored value to a valid base, and keeps it only if the whole still decodes.
    static func merge<Value: Decodable>(_ type: Value.Type, _ stored: [String: Any], onto base: [String: Any],
                                        with decoder: JSONDecoder) -> [String: Any]? {
        func decodes(_ object: [String: Any]) -> Bool {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
            return (try? decoder.decode(Value.self, from: data)) != nil
        }
        var merged = base
        guard decodes(merged) else { return nil }
        for (key, value) in stored where JSONSerialization.isValidJSONObject([key: value]) {
            var trial = merged
            trial[key] = value
            if decodes(trial) { merged = trial }
        }
        return merged
    }
    static func decode<Value: Decodable>(_ type: Value.Type, _ stored: [String: Any], onto base: [String: Any],
                                         with decoder: JSONDecoder) -> Value? {
        guard let merged = merge(type, stored, onto: base, with: decoder),
              let data = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
        return try? decoder.decode(Value.self, from: data)
    }
    /// A transcript whose file is JSON but not quite a transcript: its text and whatever else can be read.
    static func record(_ data: Data, file: URL) -> TranscriptRecord? {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        decoder.dateDecodingStrategy = .iso8601
        encoder.dateEncodingStrategy = .iso8601
        func object<Value: Encodable>(_ value: Value) -> [String: Any]? {
            (try? encoder.encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        }
        // A file is named after its transcript's identifier; without one it cannot be told from another's.
        guard var stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = (stored["id"] as? String).flatMap(UUID.init(uuidString:))
                ?? UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return nil }
        var fallback = TranscriptRecord(title: file.deletingPathExtension().lastPathComponent, source: .file, language: "auto", speechModel: "")
        fallback.id = id
        fallback.titleOrigin = nil
        fallback.status = .interrupted
        fallback.createdAt = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
        guard let base = object(fallback), let line = object(TranscriptSegment(start: 0, end: 0, text: "")) else { return nil }
        if let lines = stored["segments"] as? [Any] {
            stored["segments"] = lines.compactMap { item -> [String: Any]? in
                guard let item = item as? [String: Any], item["text"] is String else { return nil }
                // A line that has lost its identifier gets a new one; the base's own would repeat.
                var base = line
                base["id"] = UUID().uuidString
                return merge(TranscriptSegment.self, item, onto: base, with: decoder)
            }
        }
        return decode(TranscriptRecord.self, stored, onto: base, with: decoder)
    }
}

public enum KeychainStore {
    /// Tests point this at a service of their own, so they never read the person's saved keys or make
    /// macOS ask for access to them.
    nonisolated(unsafe) public static var service = "app.altranscribe.mac.api"
    private static func query(_ endpoint: String) throws -> [String: Any] {
        let scope = try APIEndpoint(endpoint).base.absoluteString
        let account = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: account]
    }
    /// SecItem calls may wait for system authorization. Never run them on the UI actor.
    private static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let value = try await Task.detached(priority: .userInitiated, operation: operation).value
        try Task.checkCancellation()
        return value
    }

    /// A settings status check needs only unencrypted attributes, never the saved secret.
    public static func contains(endpoint: String) async throws -> Bool {
        try await perform {
            var query = try query(endpoint)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            if status == errSecItemNotFound { return false }
            guard status == errSecSuccess else { throw AppError("Could not read the API key from Keychain.") }
            return true
        }
    }

    public static func read(endpoint: String) async throws -> String {
        try await perform { try readValue(endpoint: endpoint) }
    }
    private static func readValue(endpoint: String) throws -> String {
        var query = try query(endpoint)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data else {
            throw AppError("Could not read the API key from Keychain.")
        }
        return String(decoding: data, as: UTF8.self)
    }
    /// Posted after a key is saved or removed, so what depends on one can look again.
    public static let changed = Notification.Name("app.altranscribe.keys.changed")
    public static func save(_ key: String, endpoint: String) async throws {
        try await perform { try saveValue(key, endpoint: endpoint) }
        NotificationCenter.default.post(name: changed, object: nil)
    }
    private static func saveValue(_ key: String, endpoint: String) throws {
        let query = try query(endpoint)
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw AppError("Could not remove the API key.")
            }
            return
        }
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
                throw AppError("Could not save to Keychain.")
            }
        } else if status != errSecSuccess {
            throw AppError("Could not update the API key.")
        }
    }
}

public struct WhisperModel: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let bytes: Int64
    public let sha256: String
    public var filename: String { "ggml-\(id).bin" }
    public var url: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(filename)")!
    }
    public static let catalog = [
        WhisperModel(id: "tiny", title: "Tiny", bytes: 77691713, sha256: "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21"),
        WhisperModel(id: "base", title: "Base", bytes: 147951465, sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe"),
        WhisperModel(id: "small", title: "Small", bytes: 487601967, sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"),
        WhisperModel(id: "medium", title: "Medium", bytes: 1533763059, sha256: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208"),
        WhisperModel(id: "large-v3-turbo", title: "Large v3 Turbo", bytes: 1624555275, sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"),
        WhisperModel(id: "large-v3", title: "Large v3", bytes: 3095033483, sha256: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2")
    ]
    /// `progress` receives the part of the file that has arrived, from 0 to 1.
    public func download(to directory: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let expected = bytes
        var received: (@Sendable (Int64) -> Void)?
        if let progress { received = { bytes in progress(min(1, Double(bytes) / Double(expected))) } }
        let (temporary, response) = try await FileDownload.fetch(url, expected: expected, received: received)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppError("Model download failed. Please try again.")
        }
        let actualHash = try await Task.detached {
            let file = try FileHandle(forReadingFrom: temporary)
            defer { try? file.close() }
            var hash = SHA256()
            while let data = try file.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
        try Task.checkCancellation()
        guard actualHash == sha256 else {
            throw AppError("Model checksum failed. The download was not installed.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: target) }
        return target
    }
}
