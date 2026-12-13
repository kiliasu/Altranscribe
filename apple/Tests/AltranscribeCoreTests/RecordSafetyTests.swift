import Foundation
import XCTest
@testable import AltranscribeCore

/// Every file, including the stand-in for the Trash, belongs to this test's temporary library.
final class RecordSafetyTests: XCTestCase {
    private func library(trash: Bool = false) throws -> AppPaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Audio", isDirectory: true),
                             trashesDeletedFiles: trash)
        try paths.prepare()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: paths.recordings, withIntermediateDirectories: true)
        return paths
    }

    private func copies(_ paths: AppPaths, _ id: UUID) throws -> [Data] {
        let folder = paths.records.appendingPathComponent("Originals/\(id)", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .map { try Data(contentsOf: $0) }
    }

    func testStartupDurationOnALegacyAppSnapshotDoesNotRequireRecoveryOnFirstEdit() throws {
        let paths = try library(), store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "Talk", source: .file, language: "en", speechModel: "tiny")
        record.status = .completed
        record.sourcePath = "synthetic.wav"
        record.titleOrigin = nil // Older app releases already saved v2, without title provenance.
        record.segments = [TranscriptSegment(start: 0, end: 2, text: "Words")]
        try store.save(record)
        let file = paths.records.appendingPathComponent("\(record.id).json")
        let original = try Data(contentsOf: file)
        record.recordingDuration = 12.375
        try store.restoreDuration(record)
        let repaired = try Data(contentsOf: file)
        XCTAssertEqual(repaired, Data("{\"recordingDuration\":12.375,".utf8) + original.dropFirst())
        XCTAssertNil(store.recoveryFolder(for: record.id))

        let reopened = RecordStore(paths: paths)
        let loaded = try XCTUnwrap(reopened.load().records.first)
        XCTAssertNil(loaded.titleOrigin)
        let renamed = try reopened.rename(loaded, title: "My talk")
        XCTAssertEqual(renamed.recordingDuration, 12.375)
        XCTAssertEqual(renamed.segments, record.segments)
        let next = RecordStore(paths: paths)
        XCTAssertEqual(try next.load().records.first, renamed)
        try next.save(renamed)
        XCTAssertTrue(try copies(paths, record.id).isEmpty)
        XCTAssertNil(next.recoveryFolder(for: record.id))
    }

    func testInsertedDurationCannotHideVersionChangesOrLossyFields() throws {
        let paths = try library()
        var record = TranscriptRecord(title: "Talk", source: .file, language: "en", speechModel: "tiny")
        record.sourcePath = "synthetic.wav"
        record.status = .completed
        record.segments = [TranscriptSegment(start: 1.25, end: 2, text: "Words")]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let normal = String(decoding: try encoder.encode(record), as: UTF8.self)
        record.version = 1
        let legacy = String(decoding: try encoder.encode(record), as: UTF8.self)
        let variants = [
            legacy,
            normal.replacingOccurrences(of: "\"estimated\"", with: "\"speaker\":\"A\",\"estimated\""),
            normal.replacingOccurrences(of: "\"estimated\"", with: "\"translation\":null,\"estimated\""),
            normal.replacingOccurrences(of: "1.25", with: "1.250000000000000000001"),
            normal.replacingOccurrences(of: "1.25", with: "\"damaged\"")
        ]
        let file = paths.records.appendingPathComponent("\(record.id).json")
        var originals = Set<Data>()
        for input in variants {
            XCTAssertNotEqual(input, normal)
            try Data(input.utf8).write(to: file, options: .atomic)
            let store = RecordStore(paths: paths)
            var loaded = try XCTUnwrap(store.load().records.first)
            loaded.recordingDuration = 12.375
            try store.restoreDuration(loaded)
            let repaired = try Data(contentsOf: file)
            XCTAssertEqual(repaired.suffix(input.utf8.count - 1), Data(input.utf8.dropFirst()))
            XCTAssertTrue(originals.insert(repaired).inserted)
            let reopened = RecordStore(paths: paths)
            let edited = try reopened.rename(try XCTUnwrap(reopened.load().records.first), title: "Edited")
            try RecordStore(paths: paths).save(edited)
            XCTAssertEqual(Set(try copies(paths, record.id)), originals)
            XCTAssertNotNil(reopened.recoveryFolder(for: record.id))
        }
    }

    func testManagedFilenameInsertionIsRecognizedAfterRestartEvenWithQuotedCommas() throws {
        let paths = try library(), store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "访谈, \"Part 1\"", source: .microphone, language: "en", speechModel: "tiny")
        record.hasRecording = true
        record.status = .completed
        try store.save(record)
        let legacy = paths.recording(record)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audio = Data("synthetic".utf8)
        try audio.write(to: legacy)
        try store.relocateRecording(&record)
        let fresh = RecordStore(paths: paths)
        let saved = try XCTUnwrap(fresh.load().records.first)
        XCTAssertEqual(saved.recordingFilename, record.recordingFilename)
        XCTAssertNil(saved.recordingDirectory)
        let renamed = try fresh.rename(saved, title: "Interview")
        XCTAssertEqual(try Data(contentsOf: paths.recording(renamed)), audio)
        XCTAssertTrue(try copies(paths, record.id).isEmpty)
        XCTAssertNil(fresh.recoveryFolder(for: record.id))
    }

    func testDurationRepairKeepsOriginalVersionUnknownFieldsAndDamagedLines() throws {
        let paths = try library(), id = UUID()
        let store = RecordStore(paths: paths)
        let file = paths.records.appendingPathComponent("\(id).json")
        let original = Data("""
        {
          "id":"\(id)", "version":1, "title":"Lecture", "source":"file", "sourcePath":"synthetic.wav",
          "status":"archived", "chapters":[{"recordingDuration":1.00000000000000000001}],
          "segments":[{"text":"One","start":"soon"},{"note":"a future line format"}]
        }
        """.utf8)
        try original.write(to: file)
        var record = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(record.status, .interrupted)
        XCTAssertNil(record.titleOrigin)
        XCTAssertEqual(record.segments.map(\.text), ["One"])
        record.recordingDuration = 12.25
        try store.restoreDuration(record)
        let repaired = try Data(contentsOf: file)
        XCTAssertEqual(repaired.suffix(original.count - 1), original.dropFirst(),
                       "The rest of the document, even the spelling of unknown numbers, stays byte-for-byte intact")
        let loaded = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(loaded.recordingDuration, 12.25)
        XCTAssertEqual(loaded.version, 1)
        try store.restoreDuration(record)
        XCTAssertEqual(try Data(contentsOf: file), repaired, "A second repair is a no-op")
        XCTAssertTrue(try copies(paths, id).isEmpty)
        _ = try store.rename(loaded, title: "Edited")
        XCTAssertEqual(try copies(paths, id), [repaired], "An explicit edit preserves what Salvage could not read")
        XCTAssertEqual(try store.load().records.count, 1)
    }

    func testDurationRepairDoesNotReviveOrOverwriteChangedMedia() throws {
        let store = RecordStore(paths: try library())
        var record = TranscriptRecord(title: "Lecture", source: .file, language: "en", speechModel: "tiny")
        record.sourcePath = "original.wav"
        var stale = record
        stale.recordingDuration = 20
        record.sourcePath = "replacement.wav"
        try store.save(record)
        XCTAssertThrowsError(try store.restoreDuration(stale))
        XCTAssertNil(try store.load().records.first?.recordingDuration)
        record.sourcePath = stale.sourcePath
        record.recordingDuration = 30
        try store.save(record)
        XCTAssertThrowsError(try store.restoreDuration(stale))
        XCTAssertEqual(try store.load().records.first?.recordingDuration, 30)
        try store.delete(record.id)
        XCTAssertThrowsError(try store.restoreDuration(stale))
        XCTAssertTrue(try store.load().records.isEmpty)
    }

    func testExplicitNullIsFilledWithoutDroppingUnknownFields() throws {
        let paths = try library(), id = UUID()
        let store = RecordStore(paths: paths)
        let file = paths.records.appendingPathComponent("\(id).json")
        let original = Data("""
        {"id":"\(id)","source":"file","version":1,"recordingDuration":null,"unknown":{"a":[8,9]}}
        """.utf8)
        try original.write(to: file)
        var record = try XCTUnwrap(store.load().records.first)
        record.recordingDuration = 17
        try store.restoreDuration(record)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(saved["recordingDuration"] as? Double, 17)
        XCTAssertEqual(saved["version"] as? Int, 1)
        XCTAssertEqual(saved["unknown"] as? [String: [Int]], ["a": [8, 9]])
        XCTAssertEqual(try copies(paths, id), [original])
    }

    func testRecordingMigrationOnlyAddsTheFilenameAndRejectsACollision() throws {
        let paths = try library(), id = UUID()
        let store = RecordStore(paths: paths)
        let file = paths.records.appendingPathComponent("\(id).json")
        let original = Data("""
        {"id":"\(id)","version":1,"title":"Talk","source":"microphone","hasRecording":true,
         "segments":[{"text":"Opening","start":"soon"},{"future":2}],"unknown":"retain"}
        """.utf8)
        try original.write(to: file)
        var record = try XCTUnwrap(store.load().records.first)
        let legacy = paths.recording(record)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: legacy)
        let target = paths.recordings.appendingPathComponent(AppPaths.recordingFilename(for: record))
        try Data("occupied".utf8).write(to: target)
        XCTAssertThrowsError(try store.relocateRecording(&record))
        XCTAssertNil(record.recordingFilename)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: target), Data("occupied".utf8))
        try FileManager.default.removeItem(at: target)
        try store.relocateRecording(&record)
        let reloaded = try XCTUnwrap(store.load().records.first)
        XCTAssertEqual(try Data(contentsOf: paths.recording(reloaded)), Data("synthetic".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: file).suffix(original.count - 1), original.dropFirst())
    }

    func testRetryAfterAnInterruptedMigrationNeverAdoptsAnOccupiedDestination() throws {
        let paths = try library(), manager = FileManager.default
        let store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
        record.hasRecording = true
        try store.save(record)
        let legacy = paths.recording(record)
        try manager.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: legacy)
        // Force the move to fail after the new name has been persisted.
        try manager.removeItem(at: paths.recordings)
        try Data("blocked".utf8).write(to: paths.recordings)
        XCTAssertThrowsError(try store.relocateRecording(&record))
        var reloaded = try XCTUnwrap(store.load().records.first)
        let target = paths.recordings.appendingPathComponent(try XCTUnwrap(reloaded.recordingFilename))
        try manager.removeItem(at: paths.recordings)
        try manager.createDirectory(at: paths.recordings, withIntermediateDirectories: true)
        try Data("occupied".utf8).write(to: target)

        XCTAssertEqual(paths.recording(reloaded), legacy)
        XCTAssertThrowsError(try store.relocateRecording(&reloaded)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        let renamed = try store.rename(reloaded, title: "Renamed")
        XCTAssertEqual(try Data(contentsOf: paths.recording(renamed)), Data("original".utf8))
        try store.delete(renamed.id)
        XCTAssertFalse(manager.fileExists(atPath: paths.recording(renamed).path))
        XCTAssertEqual(try Data(contentsOf: target), Data("occupied".utf8))
    }

    func testImportedAndUnknownSourcesNeverMoveRenameOrDeleteOriginalMedia() throws {
        let paths = try library()
        let store = RecordStore(paths: paths)
        for source in ["file", "podcast", "microphone"] {
            let id = UUID()
            let media = paths.root.appendingPathComponent("Recordings/\(id).m4a")
            try FileManager.default.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: media)
            // A newer source can fall back to .file. An explicit import path is also a
            // reason to leave the original alone, even if other fields claim a live session.
            var object: [String: Any] = ["id": id.uuidString, "title": "Talk", "source": source, "hasRecording": true]
            if source != "podcast" { object["sourcePath"] = media.path }
            let file = paths.records.appendingPathComponent("\(id).json")
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            var record = try XCTUnwrap(store.load().records.first)
            XCTAssertEqual(record.hasRecording, true)
            XCTAssertFalse(record.hasManagedRecording)
            try store.relocateRecording(&record)
            XCTAssertNil(record.recordingFilename)
            let renamed = try store.rename(record, title: "Edited")
            XCTAssertEqual(renamed.title, "Edited")
            XCTAssertNil(renamed.recordingFilename)
            try store.delete(id)
            XCTAssertEqual(try Data(contentsOf: media), Data("original".utf8))
        }
    }

    func testEditProtectsEvenStrictlyDecodableUnknownFieldsAndRecordsTheTitleOrigin() throws {
        let paths = try library()
        let store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "Old", source: .file, language: "en", speechModel: "tiny")
        record.segments = [TranscriptSegment(start: 0, end: 2, text: "Words")]
        try store.save(record)
        let file = paths.records.appendingPathComponent("\(record.id).json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var lines = try XCTUnwrap(object["segments"] as? [[String: Any]])
        lines[0]["speaker"] = "Speaker 1"
        object["segments"] = lines
        let original = try JSONSerialization.data(withJSONObject: object)
        try original.write(to: file, options: .atomic)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(TranscriptRecord.self, from: original)
        XCTAssertNil(store.recoveryFolder(for: record.id))
        let folder = paths.records.appendingPathComponent("Originals/\(record.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertNil(store.recoveryFolder(for: record.id), "An empty folder has no recoverable document")
        let renamed = try store.rename(decoded, title: "My title")
        XCTAssertEqual(renamed.titleOrigin, .manual)
        XCTAssertEqual(try store.load().records.first?.titleOrigin, .manual)
        XCTAssertEqual(RecordStore(paths: paths).recoveryFolder(for: record.id), folder)
        XCTAssertEqual(try copies(paths, record.id), [original])
        _ = try store.rename(renamed, title: "Summary", origin: .generated)
        XCTAssertEqual(try store.load().records.first?.titleOrigin, .generated)
        XCTAssertEqual(try copies(paths, record.id), [original])
        try store.delete(record.id)
        XCTAssertTrue(try copies(paths, record.id).isEmpty)
        XCTAssertNil(store.recoveryFolder(for: record.id))
    }

    func testEditDoesNotReplaceOriginalWhenRecoveryFolderIsBlocked() throws {
        let paths = try library(), id = UUID()
        let store = RecordStore(paths: paths)
        let file = paths.records.appendingPathComponent("\(id).json")
        let original = Data("""
        {"id":"\(id)","title":"Keep","segments":[{"future":"unrecognized"}]}
        """.utf8)
        try original.write(to: file)
        let record = try XCTUnwrap(store.load().records.first)
        try Data().write(to: paths.records.appendingPathComponent("Originals"))
        XCTAssertThrowsError(try store.rename(record, title: "Edit"))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testOrdinarySnapshotsDoNotAccumulateRecoveryCopies() throws {
        let paths = try library()
        let store = RecordStore(paths: paths)
        var record = TranscriptRecord(title: "Live", source: .microphone, language: "en", speechModel: "tiny")
        for index in 0..<5 {
            record.segments.append(TranscriptSegment(start: Double(index), end: Double(index + 1), text: "Line \(index)"))
            try store.save(record)
        }
        record.status = .completed
        try RecordStore(paths: paths).save(record)
        XCTAssertTrue(try copies(paths, record.id).isEmpty)
    }

    private func session(_ store: RecordStore) throws -> (id: UUID, file: URL, audio: URL) {
        var record = TranscriptRecord(title: "Synthetic", source: .system, language: "en", speechModel: "tiny")
        record.hasRecording = true
        record.recordingDirectory = store.paths.recordings.path
        record.recordingFilename = "session.m4a"
        try store.save(record)
        let audio = store.paths.recording(record)
        try Data("audio".utf8).write(to: audio)
        return (record.id, store.paths.records.appendingPathComponent("\(record.id).json"), audio)
    }

    func testOfflineRecordingStaysUntouchedWhenOnlyTheTranscriptCanBeTrashed() throws {
        let paths = try library(trash: true)
        let trashed = paths.root.appendingPathComponent("Trashed transcript.json")
        let store = RecordStore(paths: paths) { file in
            try FileManager.default.moveItem(at: file, to: trashed)
            return trashed
        }
        let files = try session(store)
        let away = paths.root.appendingPathComponent("Disconnected", isDirectory: true)
        try FileManager.default.moveItem(at: paths.recordings, to: away)
        let original = try Data(contentsOf: files.file)
        XCTAssertEqual(try store.delete(files.id), [trashed])
        XCTAssertEqual(try Data(contentsOf: trashed), original)
        XCTAssertEqual(try Data(contentsOf: away.appendingPathComponent(files.audio.lastPathComponent)), Data("audio".utf8))
        XCTAssertTrue(try store.load().records.isEmpty)
    }

    func testTrashRefusalCannotFallBackToPermanentDeletion() throws {
        let paths = try library(trash: true)
        let store = RecordStore(paths: paths) { _ in throw CocoaError(.fileWriteNoPermission) }
        let files = try session(store)
        let original = try Data(contentsOf: files.file)
        XCTAssertThrowsError(try store.delete(files.id)) { error in
            XCTAssertEqual((error as? AppError)?.message.arguments, ["session.m4a"])
        }
        XCTAssertEqual(try Data(contentsOf: files.audio), Data("audio".utf8))
        XCTAssertEqual(try Data(contentsOf: files.file), original)
    }

    func testFailedTranscriptMoveRollsBackAudioAndRecoveryCopies() throws {
        let paths = try library(trash: true)
        let trash = paths.root.appendingPathComponent("Test Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let store = RecordStore(paths: paths) { file in
            guard file.pathExtension != "json" else { throw CocoaError(.fileWriteNoPermission) }
            let moved = trash.appendingPathComponent(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: moved)
            return moved
        }
        let files = try session(store)
        let originals = paths.records.appendingPathComponent("Originals/\(files.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        try Data("backup".utf8).write(to: originals.appendingPathComponent("recovered.json"))
        XCTAssertThrowsError(try store.delete(files.id)) { error in
            XCTAssertEqual((error as? AppError)?.message.arguments, [files.file.lastPathComponent])
        }
        XCTAssertEqual(try Data(contentsOf: files.audio), Data("audio".utf8))
        XCTAssertEqual(try copies(paths, files.id), [Data("backup".utf8)])
        XCTAssertEqual(try store.load().records.first?.id, files.id)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
    }

    func testFailedRollbackIdentifiesTheTrashedFileAndNeverOverwritesAReplacement() throws {
        let paths = try library(trash: true)
        let trashed = paths.root.appendingPathComponent("Trashed session 2.m4a")
        let store = RecordStore(paths: paths) { file in
            if file.pathExtension == "json" {
                let audio = paths.recordings.appendingPathComponent("session.m4a")
                try Data("replacement".utf8).write(to: audio, options: .withoutOverwriting)
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.moveItem(at: file, to: trashed)
            return trashed
        }
        let files = try session(store)
        XCTAssertThrowsError(try store.delete(files.id)) { error in
            XCTAssertEqual((error as? AppError)?.message.arguments, [trashed.lastPathComponent])
        }
        XCTAssertEqual(try Data(contentsOf: files.audio), Data("replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: trashed), Data("audio".utf8))
        XCTAssertEqual(try store.load().records.first?.id, files.id)
    }

    func testNoTrashURLStillIdentifiesTheRecordingForManualRecovery() throws {
        let paths = try library(trash: true)
        let trashed = paths.root.appendingPathComponent("Trashed audio.m4a")
        let store = RecordStore(paths: paths) { file in
            guard file.pathExtension != "json" else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: file, to: trashed)
            return nil
        }
        let files = try session(store)
        XCTAssertThrowsError(try store.delete(files.id)) { error in
            XCTAssertEqual((error as? AppError)?.message.key, "Deletion stopped. Restore %@ from the Trash.")
            XCTAssertEqual((error as? AppError)?.message.arguments, [files.audio.lastPathComponent])
        }
        XCTAssertEqual(try Data(contentsOf: trashed), Data("audio".utf8))
        XCTAssertEqual(try store.load().records.first?.id, files.id)
    }

    func testSuccessfulTrashAndExplicitUnstartedCleanupStaySeparate() throws {
        let paths = try library(trash: true)
        let store = RecordStore(paths: paths) { file in
            let moved = paths.root.appendingPathComponent("Trashed \(file.lastPathComponent)")
            try FileManager.default.moveItem(at: file, to: moved)
            return moved
        }
        let files = try session(store)
        let moved = try store.delete(files.id)
        XCTAssertEqual(moved.count, 2)
        XCTAssertTrue(moved.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(try store.load().records.isEmpty)
        let empty = try session(store)
        XCTAssertTrue(try store.delete(empty.id, permanently: true).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.audio.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.file.path))
        XCTAssertTrue(moved.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
}
