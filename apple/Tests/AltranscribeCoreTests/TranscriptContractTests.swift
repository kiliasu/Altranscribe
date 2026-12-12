import XCTest
@testable import AltranscribeCore

final class TranscriptContractTests: XCTestCase {
    func testLegacySettingsAndTitlesAreConservative() throws {
        func omitting<T: Codable>(_ keys: [String], from value: T) throws -> T {
            let encoded = try JSONEncoder().encode(value)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            for key in keys { fields.removeValue(forKey: key) }
            return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        var settings = AppSettings()
        settings.microphoneDeviceUID = "disconnected-USB"
        settings.liveSource = .system
        let legacy = try omitting(["liveSource"], from: settings)
        XCTAssertNil(legacy.liveSource)
        XCTAssertEqual(legacy.microphoneDeviceUID, settings.microphoneDeviceUID)
        let record = TranscriptRecord(title: "My notes", source: .file, language: "en", speechModel: "test")
        XCTAssertEqual(record.titleOrigin, .generated)
        let decoded = try omitting(["titleOrigin", "summaryRequested"], from: record)
        XCTAssertNil(decoded.titleOrigin)
        XCTAssertNil(decoded.summaryRequested)
        XCTAssertEqual(decoded.title, record.title)
    }

    func testInstrumentedAndUntimedSpeechShareAnAllOrNothingTimeline() throws {
        let audio = AudioChunk(samples: [Float](repeating: 0, count: 48_000), start: 600)
        let first: [String: Any] = ["text": "One.", "start": 0, "end": 1.5]
        let last: [String: Any] = ["text": " Two.", "start": 1.75, "end": 3]
        let lines = try XCTUnwrap(APIClient.timedSegments([first, last], text: "One. Two.", chunk: audio))
        XCTAssertEqual(lines.map(\.text), ["One.", "Two."])
        XCTAssertEqual(lines.map(\.start), [600, 601.75])
        XCTAssertEqual(lines.map(\.end), [601.5, 603])
        XCTAssertFalse(lines.contains(where: \.estimated))
        for (key, value) in [("start", 1 as Any), ("start", true), ("start", 3), ("end", 3.001),
                             ("end", Double.nan), ("text", "lost or duplicated"), ("text", "  ")] {
            var wrong = last
            wrong[key] = value
            XCTAssertNil(APIClient.timedSegments([first, wrong], text: "One. Two.", chunk: audio))
        }
        XCTAssertNil(APIClient.timedSegments([first], text: "One. Two.", chunk: audio))
        XCTAssertNil(APIClient.timedSegments(nil, text: "One. Two.", chunk: audio))
    }

    func testDraftAndRecoveryTextNeverLeakIntoAnyExportOrConfirmedTranslation() throws {
        var record = TranscriptRecord(title: "Draft", source: .system, language: "en", speechModel: "fixture")
        var line = TranscriptSegment(start: 0, end: 4, text: "New source.")
        line.translation = "STALE-TRANSLATION"
        line.translationIsProvisional = true
        line.translationSource = "Old source."
        record.segments = [line]
        var recovery = TranscriptSegment(start: 4, end: 8, text: "Another.")
        recovery.recoveredTranslation = "RECOVERY-ONLY"
        record.segments.append(recovery)
        let committed = record.committedSnapshot
        XCTAssertEqual(committed.committedSnapshot, committed)
        XCTAssertNil(committed.segments[0].translation)
        XCTAssertNil(committed.segments[0].translationSource)
        XCTAssertEqual(committed.segments[1].recoveredTranslation, "RECOVERY-ONLY")
        XCTAssertEqual(record.segments[0].translation, "STALE-TRANSLATION")
        for format in ExportFormat.allCases {
            let result = TranscriptExport.render(record, as: format)
            XCTAssertTrue(result.contains("New source."))
            XCTAssertFalse(result.contains("STALE-TRANSLATION"))
            XCTAssertFalse(result.contains("RECOVERY-ONLY"))
            var confirmed = record
            confirmed.segments[0].translationIsProvisional = nil
            confirmed.segments[0].translation = "CONFIRMED"
            XCTAssertTrue(TranscriptExport.render(confirmed, as: format).contains("CONFIRMED"))
        }
    }

    func testEngineLanguageChoicesMatchOnlyTheActiveRecognizer() throws {
        var settings = AppSettings()
        let targets = AppSettings.languages.map(\.0)
        settings.speechProvider = .cohere
        let codes = settings.languageChoices.map(\.0)
        XCTAssertEqual(codes.first, "auto")
        XCTAssertEqual(codes.count, 15)
        XCTAssertEqual(Set(codes.dropFirst()), CohereModel.languages)
        XCTAssertTrue(settings.languageChoices.allSatisfy { !$0.1.isEmpty })
        for code in ["el", "nl", "pl", "vi"] {
            settings.spokenLanguage = code
            XCTAssertEqual(settings.recognitionLanguage, code)
            for engine in [SpeechProvider.whisper, .compatible, .gemini] {
                settings.speechProvider = engine
                XCTAssertEqual(settings.spokenLanguage, "auto")
                XCTAssertEqual(settings.recognitionLanguage, "auto")
                XCTAssertEqual(settings.geminiLanguage, "auto")
                XCTAssertFalse(settings.languageChoices.contains { $0.0 == code })
            }
            settings.speechProvider = .cohere
            XCTAssertEqual(settings.recognitionLanguage, code)
        }
        XCTAssertEqual(AppSettings.languages.map(\.0), targets)
        XCTAssertFalse(targets.contains("nl"))
    }

    func testCustomServiceModelsFollowTheNormalizedEndpoint() {
        var settings = AppSettings()
        let a = "http://localhost:65431/v1", b = "http://localhost:65432/v1"
        settings.switchTextService(baseURL: a)
        settings.textModel = "ordinary-A"; settings.textModelOverride = "selected-A"
        settings.switchTextService(baseURL: "  http://LOCALHOST:65431/v1/ ")
        XCTAssertEqual(settings.textModelOverride, "selected-A")
        settings.switchTextService(baseURL: b)
        XCTAssertTrue(settings.effectiveTextModel.isEmpty)
        XCTAssertNil(settings.textModelOverride)
        settings.textModel = "selected-B"
        settings.switchTextService(baseURL: "")
        XCTAssertTrue(settings.effectiveTextModel.isEmpty)
        settings.switchTextService(baseURL: a)
        XCTAssertEqual(settings.effectiveTextModel, "selected-A")
        settings.switchTextService(to: .gemini)
        settings.switchTextService(to: .custom)
        XCTAssertEqual(settings.effectiveTextModel, "selected-A")
        settings.switchTextService(baseURL: b)
        XCTAssertEqual(settings.effectiveTextModel, "selected-B")
        settings.switchTextService(baseURL: b + "/staging")
        XCTAssertEqual(settings.effectiveTextModel, "")
    }
}
