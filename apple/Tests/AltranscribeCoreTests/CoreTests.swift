import XCTest
@preconcurrency import AVFoundation
@testable import AltranscribeCore

final class CoreTests: XCTestCase {
    func testAppleTextConfigurationAndLosslessChunking() throws {
        var settings = AppSettings()
        settings.textBaseURL = "https://api.openai.com/v1"; settings.textModel = "chosen-cloud-model"
        settings.switchTextService(provider: .apple)
        settings.translate = true
        XCTAssertEqual(settings.effectiveTextModel, NativeAppleText.modelName)
        XCTAssertFalse(settings.textModelMissing(live: false))
        XCTAssertTrue(settings.textEndpoint.isEmpty); XCTAssertTrue(settings.textModelPresets.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)), settings)
        settings.switchTextService(provider: .compatible)
        XCTAssertEqual(settings.textModel, "chosen-cloud-model")
        let text = String(repeating: "A full sentence. 保留全部内容，包括末句。🌍\n", count: 300) + "Final tail."
        let chunks = NativeAppleText.chunks(text, maximumBytes: 96)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { !$0.isEmpty && $0.utf8.count <= 96 })
        XCTAssertEqual(NativeAppleText.chunks("", maximumBytes: 96), [])
    }

    func testKeychainPresenceAndAsyncAccessStayScoped() async throws {
        let previous = KeychainStore.service
        KeychainStore.service = "app.altranscribe.mac.api.tests.\(UUID().uuidString)"
        defer { KeychainStore.service = previous }
        let endpoint = "https://keychain-test.invalid/v1"
        do {
            let missing = try await KeychainStore.contains(endpoint: endpoint)
            XCTAssertFalse(missing)
            try await KeychainStore.save("review-test-value", endpoint: endpoint)
            let present = try await KeychainStore.contains(endpoint: endpoint)
            let other = try await KeychainStore.contains(endpoint: "https://keychain-test.invalid/other")
            let value = try await KeychainStore.read(endpoint: endpoint)
            XCTAssertTrue(present); XCTAssertFalse(other)
            XCTAssertEqual(value, "review-test-value")
            try await KeychainStore.save("", endpoint: endpoint)
            let removed = try await KeychainStore.contains(endpoint: endpoint)
            XCTAssertFalse(removed)
        } catch {
            try? await KeychainStore.save("", endpoint: endpoint)
            throw error
        }
    }

    func testEndpointRejectsCredentialLeaksAndNonLocalHTTP() throws {
        for invalid in ["http://example.com/v1", "https://user:password@example.com/v1", "https://example.com/v1?key=secret", "https://example.com/#secret", "file:///tmp/model", "http://localhost.example.com/v1"] {
            XCTAssertThrowsError(try APIEndpoint(invalid), invalid)
        }
        XCTAssertTrue(try APIEndpoint("http://127.0.0.1:11434/v1").isLoopback)
        XCTAssertTrue(try APIEndpoint("http://[::1]:11434/v1").isLoopback)
        XCTAssertEqual(try APIEndpoint("https://EXAMPLE.COM/api/v1/").url("chat/completions").absoluteString, "https://example.com/api/v1/chat/completions")
    }

    func testWaveHeaderAndClamping() {
        let wave = WaveEncoder.encode([-2, -1, 0, 1, 2, .nan])
        XCTAssertEqual(wave.count, 56)
        XCTAssertEqual(String(data: wave[0..<4], encoding: .utf8), "RIFF")
        XCTAssertEqual(String(data: wave[8..<16], encoding: .utf8), "WAVEfmt ")
        XCTAssertEqual(Array(wave[24..<28]), [0x80, 0x3e, 0, 0])
        XCTAssertEqual(Array(wave[44..<46]), [0x00, 0x80])
        XCTAssertEqual(Array(wave[50..<52]), [0xff, 0x7f])
        XCTAssertEqual(Array(wave[54..<56]), [0, 0])
    }

    func testChunkerKeepsFinalWordsAndMonotonicOffsets() {
        var chunker = AudioChunker(seconds: 1)
        XCTAssertTrue(chunker.append([Float](repeating: 0.1, count: 10_000)).isEmpty)
        let chunks = chunker.append([Float](repeating: 0.2, count: 23_000))
        XCTAssertEqual(chunks.map(\.start), [0, 1])
        XCTAssertEqual(chunks.map { $0.samples.count }, [16_000, 16_000])
        let tail = chunker.flush()
        XCTAssertEqual(tail?.samples.count, 1000)
        XCTAssertEqual(tail?.start, 2)
        XCTAssertNil(chunker.flush())
        XCTAssertEqual(chunker.duration, 2.0625)
        XCTAssertEqual(chunker.append([Float](repeating: 1, count: 16_000)).first?.start, 2.0625)
    }

    func testAtomicPersistenceRecoverySearchAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordStore(paths: AppPaths(root: root))
        var record = TranscriptRecord(title: "Lecture", source: .file, language: "en", speechModel: "tiny")
        var segment = TranscriptSegment(start: 0, end: 2, text: "A capacitor")
        segment.translation = "一个电容器"
        record.segments = [segment]
        try store.save(record)
        try Data("broken".utf8).write(to: store.paths.records.appendingPathComponent("broken.json"))
        let recovered = try store.load()
        XCTAssertEqual(recovered.unreadable, 1)
        XCTAssertEqual(recovered.records.first?.status, .interrupted)
        XCTAssertEqual(recovered.records.first?.segments, [segment])
        XCTAssertTrue(record.matches("CAPACITOR"))
        XCTAssertTrue(record.matches("电容"))
        XCTAssertFalse(record.matches("inductor"))
        record.status = .completed
        try store.save(record)
        XCTAssertEqual(try store.load().records.count, 1)
        XCTAssertEqual(try store.load().records.first?.status, .completed)
        try store.delete(record.id)
        XCTAssertTrue(try store.load().records.isEmpty)
    }

    func testGeminiDefaultsToTheNewModelsUnlessAnotherWasChosen() throws {
        let store = RecordStore(paths: AppPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.paths.prepare()
        func models(_ settings: AppSettings) -> [String] {
            [settings.effectiveGeminiSpeechModel, settings.liveSpeechModel(direct: false), settings.liveSpeechModel(direct: true)]
        }
        let newest = ["gemini-transcribe-1", "gemini-transcribe-live-1", "gemini-4-live-translate"]
        let older = ["gemini-3.5-transcribe", "gemini-3.5-transcribe-live", "gemini-3.5-live-translate-preview"]
        var fresh = AppSettings(); fresh.speechProvider = .gemini
        XCTAssertEqual(models(fresh), newest)

        // A settings file of 1.0.1 or before always names a file model, and only a name that was typed
        // in was anyone's choice. The live models could not be chosen at all.
        for (saved, expected) in [("gemini-3.5-transcribe", newest[0]), ("gemini-2.5-flash", newest[0]), ("gemini-2.5-pro", newest[0]),
                                  ("", newest[0]), (" my-tuned-model ", "my-tuned-model")] {
            var file = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(fresh)) as? [String: Any])
            file["geminiSpeechModel"] = saved
            XCTAssertNil(file["geminiFileModel"]); XCTAssertNil(file["geminiLiveModel"]); XCTAssertNil(file["geminiLiveTranslationModel"])
            try JSONSerialization.data(withJSONObject: file).write(to: store.paths.settings)
            XCTAssertEqual(models(try store.loadSettings()), [expected] + newest.dropFirst(), "\"\(saved)\" in the file")
        }

        // Choosing a 3.5 model is kept through saving and loading, each of the three on its own.
        var settings = fresh
        settings.geminiFileModel = older[0]; try store.saveSettings(settings)
        XCTAssertEqual(models(try store.loadSettings()), [older[0], newest[1], newest[2]])
        settings.selectLiveSpeechModel(older[1], direct: false); settings.selectLiveSpeechModel(older[2], direct: true)
        try store.saveSettings(settings)
        settings = try store.loadSettings()
        XCTAssertEqual(models(settings), older)
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.settings)) as? [String: Any])
        XCTAssertNotNil(file["geminiSpeechModel"], "Versions up to 1.0.1 read this one")

        settings = fresh
        XCTAssertEqual(GeminiSpeechModels.file, ["gemini-transcribe-1", "gemini-3.5-transcribe"])
        XCTAssertEqual(GeminiSpeechModels.title("gemini-4-live-translate"), "gemini-4-live-translate")
        XCTAssertEqual(GeminiSpeechModels.title("gemini-3.5-live-translate-preview"), L("%@ (legacy)", "gemini-3.5-live-translate-preview"))
        XCTAssertEqual(Localization.text("%@ (legacy)", language: .simplifiedChinese), "%@（旧版）")
        XCTAssertEqual(GeminiSpeechModels.title("my-tuned-model"), "my-tuned-model", "A name typed in long ago is shown as it is")
        XCTAssertEqual(settings.liveSpeechModelChoices(direct: false), ["gemini-transcribe-live-1", "gemini-3.5-transcribe-live"])
        XCTAssertEqual(settings.liveSpeechModelChoices(direct: true), ["gemini-4-live-translate", "gemini-3.5-live-translate-preview"])

        // Every model reaches the service by its own name, in the shape the Live API documents.
        for (direct, modality) in [(false, "TEXT"), (true, "AUDIO")] {
            settings.translate = direct
            for model in settings.liveSpeechModelChoices(direct: direct) {
                settings.selectLiveSpeechModel(model, direct: direct)
                let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
                XCTAssertEqual(restored, settings)
                let setup = try XCTUnwrap(restored.cloudSetup()["setup"] as? [String: Any])
                XCTAssertEqual(setup["model"] as? String, "models/" + model)
                let generation = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
                XCTAssertEqual(generation["responseModalities"] as? [String], [modality])
                XCTAssertEqual((generation["translationConfig"] as? [String: Any])?["targetLanguageCode"] as? String, direct ? "zh-Hans" : nil)
                XCTAssertNotNil(setup["inputAudioTranscription"])
            }
        }
        XCTAssertEqual(settings.liveSpeechModel(direct: false), "gemini-3.5-transcribe-live", "The two modes are chosen apart")

        XCTAssertEqual(GeminiSpeechModels.renewal(of: "gemini-4-live-translate").by, .seconds(3330), "Sessions of 60 minutes")
        for model in GeminiSpeechModels.liveTranscription + ["gemini-3.5-live-translate-preview"] {
            XCTAssertEqual(GeminiSpeechModels.renewal(of: model).by, .seconds(570), "Connections of 10 minutes")
        }
        settings.speechProvider = .compatible
        XCTAssertTrue(settings.liveSpeechModelChoices(direct: false).isEmpty)
        XCTAssertEqual(settings.liveSpeechModel(direct: true), "gpt-realtime-translate")
    }

    func testTextServiceMemoryStartReadinessAndDisplayNames() {
        var settings = AppSettings()
        settings.textBaseURL = "https://api.openai.com/v1"; settings.textModel = "gpt-6-luna"
        settings.switchTextService(provider: .anthropic)
        XCTAssertEqual(settings.textModel, "claude-sonnet-5-5", "A new service starts from its first preset, never a stale name")
        settings.textModelOverride = "claude-custom"
        settings.switchTextService(provider: .gemini)
        XCTAssertEqual(settings.textModel, "gemini-3.5-flash-lite"); XCTAssertNil(settings.textModelOverride)
        settings.switchTextService(provider: .compatible)
        XCTAssertEqual(settings.textModel, "gpt-6-luna", "Switching back restores the model chosen for that service")
        settings.switchTextService(provider: .anthropic)
        XCTAssertEqual(settings.textModel, "claude-custom", "A custom name is remembered as the service's model")
        settings.switchTextService(provider: .compatible, baseURL: "http://127.0.0.1:11434/v1")
        XCTAssertEqual(settings.textModel, "", "A local service has no presets until its list is fetched")
        XCTAssertEqual(settings.textService, .ollama)
        XCTAssertEqual(settings.textServiceTitle, "Ollama")

        settings.textModel = "ollama-model"
        settings.switchTextService(baseURL: "http://127.0.0.1:1234/v1")
        XCTAssertEqual(settings.textModel, "", "Different ports are different services")
        settings.textModel = "studio-model"
        settings.switchTextService(baseURL: "http://127.0.0.1:11434/v1/")
        XCTAssertEqual(settings.textModel, "ollama-model", "Normalize a trailing slash without mixing ports")
        settings.switchTextService(baseURL: "http://127.0.0.1:11434/another-api")
        XCTAssertEqual(settings.textModel, "", "Different API paths must not inherit one another's model")

        settings.translate = true
        XCTAssertTrue(settings.textModelMissing(live: true)); XCTAssertTrue(settings.textModelMissing(live: false))
        settings.speechProvider = .gemini
        XCTAssertFalse(settings.textModelMissing(live: true), "Live direct translation needs only the speech service")
        XCTAssertTrue(settings.textModelMissing(live: false), "File translation still needs the text model")
        settings.summarize = true
        XCTAssertTrue(settings.textModelMissing(live: true))
        XCTAssertEqual(settings.liveSpeechModel, "gemini-4-live-translate")
        XCTAssertEqual(settings.effectiveGeminiSpeechModel, "gemini-transcribe-1")

        settings.speechProvider = .compatible; settings.speechBaseURL = "http://127.0.0.1:8080/v1"
        XCTAssertEqual(settings.speechServiceTitle, "127.0.0.1", "Another server is named by its host")
        settings.speechBaseURL = "https://api.openai.com/v1"
        XCTAssertEqual(settings.speechServiceTitle, "OpenAI")
        settings.speechProvider = .gemini
        XCTAssertEqual(settings.speechServiceTitle, "Gemini")
        XCTAssertEqual(AppSettings.speechModelDisplayName("nemotron-en-0.6b"), L("Nemotron English"))
        XCTAssertEqual(AppSettings.speechModelDisplayName("parakeet-tdt-0.6b-v3-coreml"), "Parakeet v3")
        XCTAssertEqual(AppSettings.speechModelDisplayName("gpt-transcribe"), "gpt-transcribe")
        XCTAssertEqual(AppSettings.speechModelDisplayName("Apple SpeechTranscriber · en-US"), SpeechProvider.appleSpeech.title,
                       "Records from before keep their stored name and show the engine")
        XCTAssertEqual(AppSettings.appleSpeechLocale(of: "Apple SpeechTranscriber · en-US"), "en-US")
        XCTAssertNil(AppSettings.appleSpeechLocale(of: "nemotron-en-0.6b"))
    }

    /// "·" joins the date and length under a transcript's title and nothing else: no string, model name or service
    /// name may bring one back.
    func testNoStringOrNameJoinsWordsWithADot() throws {
        for language in ["en", "zh-Hans"] {
            let folder = try XCTUnwrap(Localization.resources.url(forResource: language, withExtension: "lproj"))
            let strings = try XCTUnwrap(NSDictionary(contentsOf: folder.appendingPathComponent("Localizable.strings")) as? [String: String])
            XCTAssertFalse(strings.contains { $0.key.contains("·") || $0.value.contains("·") }, language)
        }
        var settings = AppSettings()
        settings.speechProvider = .compatible; settings.speechBaseURL = "http://127.0.0.1:8080/v1"
        settings.textProvider = .compatible; settings.textBaseURL = "https://llm.example.com/v1"
        XCTAssertFalse(settings.speechServiceTitle.contains("·") || settings.textServiceTitle.contains("·"))
        let stored = NemotronModel.catalog.map(\.id) + FluidAudioModel.allCases.map(\.id) + [CohereModel.id, "Apple SpeechTranscriber · en-US"]
        XCTAssertFalse(stored.map(AppSettings.speechModelDisplayName).contains { $0.contains("·") })
        XCTAssertFalse(NemotronModel.catalog.contains { $0.title.contains("·") })
        let models = GeminiSpeechModels.file + GeminiSpeechModels.liveTranscription + GeminiSpeechModels.liveTranslation
        XCTAssertFalse(models.map(GeminiSpeechModels.title).contains { $0.contains("·") })
    }

    func testTextServicesAreToldApartByAddressAndACustomServerIsKept() {
        var settings = AppSettings()
        XCTAssertEqual(settings.textService, .ollama, "The default text service is Ollama on this Mac")
        settings.switchTextService(to: .openAI)
        XCTAssertEqual(settings.textProvider, .compatible)
        XCTAssertEqual(settings.textService, .openAI)
        XCTAssertFalse(settings.textModel.isEmpty, "OpenAI starts from its first preset")
        settings.switchTextService(to: .custom)
        XCTAssertEqual(settings.textService, .custom)
        XCTAssertEqual(settings.textBaseURL, "", "A custom server starts with an empty address")
        settings.textBaseURL = "https://llm.example.com/v1"
        XCTAssertEqual(settings.textServiceTitle, "llm.example.com")
        settings.switchTextService(to: .anthropic)
        XCTAssertEqual(settings.textProvider, .anthropic)
        settings.switchTextService(to: .custom)
        XCTAssertEqual(settings.textBaseURL, "https://llm.example.com/v1", "Coming back to the custom server brings its address back")
        settings.switchTextService(to: .appleIntelligence)
        XCTAssertEqual(settings.textProvider, .apple)
        XCTAssertFalse(TextService.appleIntelligence.takesKey); XCTAssertFalse(TextService.ollama.takesKey)
        XCTAssertTrue(TextService.custom.takesKey)
        settings.textProvider = .compatible
        settings.textBaseURL = "http://localhost:11434/v1"
        XCTAssertEqual(settings.textService, .ollama)
        settings.textBaseURL = "http://localhost:1234/v1"
        XCTAssertEqual(settings.textService, .custom, "Another port is another server")
        // An address still being typed stays a custom server until it is whole, and choosing a service then sets it.
        for partial in ["http://localhost:11434", "http://127.0.0.1:11434/", "https://api.openai.com", "https://api.openai.com/v"] {
            settings.textBaseURL = partial
            XCTAssertEqual(settings.textService, .custom, partial)
        }
        settings.textBaseURL = "https://api.openai.com/v1/"
        XCTAssertEqual(settings.textService, .openAI)
        settings.textBaseURL = "http://localhost:11434"
        settings.switchTextService(to: .ollama)
        XCTAssertEqual(settings.textBaseURL, TextService.ollamaAddress)
        XCTAssertEqual(settings.textService, .ollama)
        let stored = try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(stored, settings)
    }

    func testExportsEscapeHTMLAndRetainBilingualContent() {
        var record = TranscriptRecord(title: "<script>alert('x')</script>", source: .file, language: "en", speechModel: "tiny")
        var segment = TranscriptSegment(start: 65, end: 70, text: "A & B < C", estimated: true)
        segment.translation = "甲和乙"
        record.segments = [segment]
        let html = TranscriptExport.render(record, as: .html)
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertTrue(html.contains("&lt;script&gt;"))
        XCTAssertTrue(html.contains("A &amp; B &lt; C"))
        for format in ExportFormat.allCases {
            let result = TranscriptExport.render(record, as: format)
            XCTAssertTrue(result.contains("甲和乙"))
            XCTAssertTrue(result.contains("01:05"))
            // A subtitle cue has only its times and its text.
            XCTAssertEqual(result.contains("≈"), ![ExportFormat.subtitles, .webVTT].contains(format), format.rawValue)
        }
    }

    func testSubtitlesNumberTheCuesAndKeepThemApart() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
        var first = TranscriptSegment(start: 0.1, end: 22.345, text: "A first line")
        first.translation = "第一句"
        // Ends after the next line starts: the cue gives way when that line begins.
        let second = TranscriptSegment(start: 23, end: 40, text: "A second line\n\nwith a blank line inside")
        // No known end: two seconds on screen.
        let third = TranscriptSegment(start: 32.8, end: 32.8, text: "A third line")
        let last = TranscriptSegment(start: 3_725.5, end: 3_730, text: "After an hour")
        record.segments = [first, second, third, last]
        XCTAssertEqual(TranscriptExport.render(record, as: .subtitles), """
        1
        00:00:00,100 --> 00:00:22,345
        A first line
        第一句

        2
        00:00:23,000 --> 00:00:32,800
        A second line
        with a blank line inside

        3
        00:00:32,800 --> 00:00:34,800
        A third line

        4
        01:02:05,500 --> 01:02:10,000
        After an hour

        """)
        XCTAssertEqual(TranscriptExport.render(TranscriptRecord(title: "Empty", source: .file, language: "en", speechModel: "tiny"), as: .subtitles), "")
        XCTAssertEqual(ExportFormat.subtitles.rawValue, "srt")

        // WebVTT: the same cues, after its header, with dots before the milliseconds.
        XCTAssertEqual(TranscriptExport.render(record, as: .webVTT), """
        WEBVTT

        1
        00:00:00.100 --> 00:00:22.345
        A first line
        第一句

        2
        00:00:23.000 --> 00:00:32.800
        A second line
        with a blank line inside

        3
        00:00:32.800 --> 00:00:34.800
        A third line

        4
        01:02:05.500 --> 01:02:10.000
        After an hour

        """)
        XCTAssertEqual(TranscriptExport.render(TranscriptRecord(title: "Empty", source: .file, language: "en", speechModel: "tiny"), as: .webVTT), "WEBVTT\n")
        XCTAssertEqual(ExportFormat.webVTT.rawValue, "vtt")
    }

    func testWebVTTEscapesWhatItWouldReadAsMarkup() {
        var record = TranscriptRecord(title: "Markup", source: .file, language: "en", speechModel: "tiny")
        var line = TranscriptSegment(start: 1, end: 2, text: "Use <b> & --> here")
        line.translation = "用 <i> 和 &"
        record.segments = [line]
        let vtt = TranscriptExport.render(record, as: .webVTT)
        XCTAssertTrue(vtt.contains("Use &lt;b&gt; &amp; → here"), vtt)
        XCTAssertTrue(vtt.contains("用 &lt;i&gt; 和 &amp;"), vtt)
        XCTAssertEqual(vtt.components(separatedBy: "-->").count - 1, 1, "Only the timing line has an arrow")
        XCTAssertEqual(ExportFormat.webVTT.title, L("Subtitles (WebVTT)"))
    }

    func testDeletedFilesGoToTheTrashOnlyInThePersonsOwnLibrary() throws {
        XCTAssertTrue(AppPaths().trashesDeletedFiles)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(AppPaths(root: root).trashesDeletedFiles, "A store in another place, as tests use, leaves nothing in the Trash")

        func record(in store: RecordStore) throws -> (TranscriptRecord, [URL]) {
            var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "tiny")
            record.hasRecording = true
            record.recordingDirectory = store.paths.recordings.path
            record.recordingFilename = AppPaths.recordingFilename(for: record)
            try store.save(record)
            try FileManager.default.createDirectory(at: store.paths.recordings, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: store.paths.recording(record))
            return (record, [store.paths.records.appendingPathComponent("\(record.id).json"), store.paths.recording(record)])
        }
        let plain = RecordStore(paths: AppPaths(root: root))
        let (removed, removedFiles) = try record(in: plain)
        XCTAssertEqual(try plain.delete(removed.id), [])
        XCTAssertTrue(removedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })

        let recoverable = RecordStore(paths: AppPaths(root: root, trashesDeletedFiles: true))
        let (trashed, trashedFiles) = try record(in: recoverable)
        let inTrash = try recoverable.delete(trashed.id)
        defer { inTrash.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(inTrash.count, 2, "The transcript and its recording both go to the Trash")
        XCTAssertTrue(trashedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(inTrash.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try inTrash.first { $0.pathExtension == "m4a" }.map { try Data(contentsOf: $0) }, Data("audio".utf8))
        XCTAssertTrue(try recoverable.load().records.isEmpty)
    }
}

private final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
    nonisolated(unsafe) static var headers: [String: String] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class APITests: XCTestCase, @unchecked Sendable {
    func testAppleTranslationUsesLectureContextWithoutRepeatingIt() async throws {
        guard ProcessInfo.processInfo.environment["ALTRANSCRIBE_APPLE_SENTENCE_SMOKE"] == "1" else {
            throw XCTSkip("Opt in to two real on-device translation requests.")
        }
        var settings = AppSettings(); settings.textProvider = .apple; settings.targetLanguage = "zh"
        let context = "We want the destination to tell the source to slow down. The destination receives a packet."
        let passages = ["I need to reserve room in a packet.", "We want the destination to tell the source when it is ready to accept more packets."]
        for passage in passages {
            let result = try await client().translate(passage, sourceLanguage: "en", context: context, settings: settings, key: "")
            XCTAssertTrue(result.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
            XCTAssertFalse(result.contains("房间"), "Packet space must use the lecture's networking context")
            XCTAssertFalse(result.contains("减慢"), "Do not repeat the preceding sentence")
            print("LECTURE_TRANSLATION \(passage) => \(result)")
        }
    }

    func testAppleTextNeverFallsBackToHTTP() async throws {
        StubProtocol.handler = { _ in XCTFail("The Apple provider must not use HTTP"); return (500, Data()) }
        let api = client()
        var settings = AppSettings(); settings.textProvider = .apple
        let models = try await api.models(endpoint: "", provider: .apple, key: "")
        XCTAssertEqual(models, [NativeAppleText.modelName])
        if let issue = NativeAppleText.availabilityIssue {
            do {
                _ = try await api.translate("Hello", sourceLanguage: "en", context: "", settings: settings, key: "")
                XCTFail("Unavailable Apple Intelligence must not run a request")
            } catch let error as AppError { XCTAssertEqual(error.message, issue) }
        }
        let configuration = settings
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await api.summarize("A meeting about the release.", language: "en", settings: configuration, key: "")
        }
        do { _ = try await cancelled.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError { }

        guard ProcessInfo.processInfo.environment["ALTRANSCRIBE_APPLE_TEXT_SMOKE"] == "1" else { return }
        try NativeAppleText.checkAvailability()
        settings.targetLanguage = "zh"
        let translation = try await api.translate("The microphone test is on Monday at 9 AM. Alex will prepare the recording.",
                                                  sourceLanguage: "en", context: "", settings: settings, key: "")
        XCTAssertTrue(translation.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
        XCTAssertTrue(translation.contains("9"))
        let transcript = (1...28).map {
            "Meeting note \($0): The team reviewed microphone recordings and verified the exported transcripts. Alex checked the English text. Mei checked the Chinese translation. No new issues were found."
        }.joined(separator: "\n") + "\nFinal decision: The release is approved for Thursday. The essential recovery code is 4719. This code must appear in the handover summary."
        let summary = try await api.summarize(transcript, language: "zh", settings: settings, key: "")
        XCTAssertFalse(summary.title?.isEmpty ?? true)
        XCTAssertTrue(summary.summary.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
        XCTAssertTrue(summary.summary.contains("4719"), "The summary must retain the final section's essential decision")
        print("APPLE LOCAL TRANSLATION: \(translation)")
        print("APPLE LOCAL SUMMARY: \(summary.title ?? "") — \(summary.summary)")
        let passages = ["And so, my fellow Americans", "ask not what your country can do for you.", "Ask what you can do for your country"]
        var previous = ""
        for passage in passages {
            let translated = try await api.translate(passage, sourceLanguage: "en", context: previous, settings: settings, key: "")
            XCTAssertTrue(translated.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
            if passage == passages.last {
                XCTAssertFalse(translated.contains("同胞"), "Previous passages must not replace the current translation")
                XCTAssertTrue(translated.contains("为国家") || translated.contains("为你的国家") || translated.contains("为祖国"))
            }
            print("APPLE LOCAL QUOTE: \(translated)")
            previous += passage + " "
        }
        let short = try await api.summarize(passages.joined(separator: " "), language: "zh", settings: settings, key: "")
        XCTAssertTrue(short.summary.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
        XCTAssertTrue(short.title?.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ?? false)
        print("APPLE LOCAL SHORT SUMMARY: \(short.title ?? "") — \(short.summary)")
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open(); defer { stream.close() }
        var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }
    private func client() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return APIClient(session: URLSession(configuration: config))
    }
    func testAuthenticationIsScopedAndLocalServiceNeedsNoKey() throws {
        let api = client()
        XCTAssertThrowsError(try api.request(endpoint: "https://example.com/v1", path: "models", key: ""))
        let local = try api.request(endpoint: "http://localhost:11434/v1", path: "chat/completions", key: "")
        XCTAssertNil(local.value(forHTTPHeaderField: "Authorization"))
        let google = try api.request(endpoint: "https://generativelanguage.googleapis.com/v1beta", path: "models", key: "test-key", auth: "google")
        XCTAssertEqual(google.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
        XCTAssertNil(google.value(forHTTPHeaderField: "Authorization"))
    }
    func testCompatibleTranscriptionRetainsCompleteTimestampsAndRejectsInconsistentOnes() async throws {
        var settings = AppSettings()
        settings.speechProvider = .compatible
        settings.speechBaseURL = "http://localhost:65432/v1"
        let chunk = AudioChunk(samples: [Float](repeating: 0.1, count: 48_000), start: 600)
        StubProtocol.handler = { _ in
            (200, Data(#"{"text":"One. Two.","segments":[{"start":0,"end":1.25,"text":"One."},{"start":1.5,"end":3,"text":" Two."}]}"#.utf8))
        }
        let timed = try await client().transcribe(chunk, settings: settings, key: "")
        XCTAssertEqual(timed.map(\.text), ["One.", "Two."])
        XCTAssertEqual(timed.map(\.start), [600, 601.5])
        XCTAssertEqual(timed.map(\.end), [601.25, 603])
        XCTAssertFalse(timed.contains(where: \.estimated))
        StubProtocol.handler = { _ in
            (200, Data(#"{"text":"One. Two.","segments":[{"start":0,"end":1.25,"text":"One."}]}"#.utf8))
        }
        let fallback = try await client().transcribe(chunk, settings: settings, key: "")
        XCTAssertEqual(fallback.map(\.text), ["One. Two."])
        XCTAssertEqual(fallback.first?.estimated, true)
        XCTAssertEqual(fallback.first?.end, 603)
    }

    func testOpenAITranscriptionRequestAndEstimatedTimes() async throws {
        let names = OpenAITranscriptionModel.allCases.map(\.rawValue) + ["local-whisper"]
        for name in names {
            var settings = AppSettings(); settings.speechProvider = .compatible
            settings.speechModelOverride = " \(name) "
            settings.sourceLanguage = "en"; settings.vocabulary = "Codex，Altranscribe\nSwift"
            StubProtocol.handler = { request in
                XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                let body = String(decoding: try self.requestBody(request), as: UTF8.self)
                XCTAssertTrue(body.contains("name=\"model\"\r\n\r\n\(name)\r\n"))
                XCTAssertTrue(body.contains("name=\"response_format\"\r\n\r\njson\r\n"))
                XCTAssertEqual(body.contains("name=\"languages[]\""), name == "gpt-transcribe")
                XCTAssertEqual(body.contains("name=\"language\""), name != "gpt-transcribe")
                XCTAssertEqual(body.contains("name=\"keywords[]\""), name == "gpt-transcribe")
                let hasPrompt = name != "gpt-transcribe" && name != "gpt-4o-transcribe-diarize" && name != "local-whisper"
                XCTAssertEqual(body.contains("name=\"prompt\""), hasPrompt)
                XCTAssertEqual(body.contains("name=\"chunking_strategy\"\r\n\r\nauto\r\n"), name == "gpt-4o-transcribe-diarize")
                if name == "gpt-transcribe" {
                    for keyword in ["Codex", "Altranscribe", "Swift"] {
                        XCTAssertTrue(body.contains("name=\"keywords[]\"\r\n\r\n\(keyword)\r\n"))
                    }
                }
                return (200, Data(#"{"text":"Hello world."}"#.utf8))
            }
            let output = try await client().transcribe(AudioChunk(samples: [Float](repeating: 0, count: 16_000), start: 8), settings: settings, key: "test-key")
            XCTAssertEqual(output.first?.text, "Hello world.")
            XCTAssertEqual(output.first?.start, 8)
            XCTAssertEqual(output.first?.end, 9)
            XCTAssertEqual(output.first?.estimated, true)
        }
        StubProtocol.handler = { _ in XCTFail("Invalid settings must not send a paid request"); return (200, Data()) }
        for name in ["", "gpt-live-transcribe", "gpt-realtime-whisper", "gpt-transcribe"] {
            var settings = AppSettings(); settings.speechProvider = .compatible
            settings.speechModelOverride = name; settings.vocabulary = "<invalid>"
            do {
                _ = try await client().transcribe(AudioChunk(samples: [0], start: 0), settings: settings, key: "test-key")
                XCTFail("Expected unsupported model or invalid vocabulary")
            } catch { XCTAssertTrue(error is AppError) }
        }
    }
    func testServicesThatRefuseAModelOrCannotBeReachedSaySo() async throws {
        defer { StubProtocol.handler = nil }
        var settings = AppSettings(); settings.textProvider = .gemini; settings.textModel = "gemini-9-ultra"
        StubProtocol.handler = { _ in (404, Data(#"{"error":{"code":404,"message":"models/gemini-9-ultra is not found for API version v1beta, or is not supported for createInteraction.","status":"NOT_FOUND"}}"#.utf8)) }
        func message(_ settings: AppSettings) async -> String? {
            do { _ = try await client().complete(system: "s", user: "u", settings: settings, key: "test-key"); return nil }
            catch { return (error as? AppError)?.message.rendered(language: .english) }
        }
        let gemini = await message(settings)
        XCTAssertEqual(gemini, "Choose another model; this API key can't use gemini-9-ultra.")
        settings.textProvider = .compatible; settings.textBaseURL = "https://api.openai.com/v1"; settings.textModel = "gpt-9"
        StubProtocol.handler = { _ in (404, Data(#"{"error":{"message":"The model `gpt-9` does not exist or you do not have access to it.","type":"invalid_request_error","code":"model_not_found"}}"#.utf8)) }
        let openAI = await message(settings)
        XCTAssertEqual(openAI, "Choose another model; this API key can't use gpt-9.")
        settings.textBaseURL = "http://127.0.0.1:65432/v1"
        let local = await message(settings)
        XCTAssertEqual(local, "This server does not offer gpt-9. Choose another model in Settings.")
        settings.textBaseURL = "https://api.openai.com/v1"
        StubProtocol.handler = { _ in (404, Data("<html>Not Found</html>".utf8)) }
        let path = await message(settings)
        XCTAssertEqual(path, "Check the server address and model name (HTTP 404).", "A wrong address is not taken for a missing model")
        StubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let offline = await message(settings)
        XCTAssertEqual(offline, "Connect to the internet and try again.")

        settings.textProvider = .anthropic; settings.textModel = "claude-sonnet-9"
        StubProtocol.handler = { _ in (404, Data(#"{"type":"error","error":{"type":"not_found_error","message":"model: claude-sonnet-9"}}"#.utf8)) }
        let anthropic = await message(settings)
        XCTAssertEqual(anthropic, "Choose another model; this API key can't use claude-sonnet-9.")

        var form = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
        form.httpBody = Data("--b\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n--b--".utf8)
        XCTAssertEqual(APIClient.requestedModel(form), "whisper-1")
    }

    func testServiceErrorsAreReadTheWayEachProviderWritesThem() throws {
        func problem(_ json: String) -> ServiceProblem? { ServiceProblem(data: Data(json.utf8)) }
        let gemini = try XCTUnwrap(problem(#"{"error":{"code":404,"message":"models/gemini-x is not found for API version v1beta","status":"NOT_FOUND"}}"#))
        XCTAssertTrue(gemini.unavailableModel); XCTAssertEqual(gemini.model, "gemini-x"); XCTAssertFalse(gemini.refusedKey)
        let openAI = try XCTUnwrap(problem(#"{"error":{"message":"The model `gpt-x` does not exist","type":"invalid_request_error","code":"model_not_found"}}"#))
        XCTAssertTrue(openAI.unavailableModel)
        let anthropic = try XCTUnwrap(problem(#"{"type":"error","error":{"type":"not_found_error","message":"model: claude-x"}}"#))
        XCTAssertTrue(anthropic.unavailableModel); XCTAssertEqual(anthropic.model, "claude-x")
        let key = try XCTUnwrap(problem(#"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT"}}"#))
        XCTAssertTrue(key.refusedKey); XCTAssertFalse(key.unavailableModel)
        // A language or a parameter the service does not support is not a missing model.
        let language = try XCTUnwrap(problem(#"{"error":{"code":400,"message":"Language code xx is not supported.","status":"INVALID_ARGUMENT"}}"#))
        XCTAssertFalse(language.unavailableModel)
        XCTAssertNil(problem("<html>Bad Gateway</html>"))
    }

    func testGeminiRejectsTruncatedResultsAndExcludesThoughts() async throws {
        var settings = AppSettings(); settings.textProvider = .gemini; settings.textModel = "gemini-2.5-flash"
        StubProtocol.handler = { _ in (200, Data(#"{"status":"completed","steps":[{"type":"thought","content":[{"type":"text","text":"private reasoning"}]},{"type":"model_output","content":[{"type":"text","text":"translation"}]}]}"#.utf8)) }
        let result = try await client().complete(system: "translate", user: "text", settings: settings, key: "test-key")
        XCTAssertEqual(result, "translation")
        StubProtocol.handler = { _ in (200, Data(#"{"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"partial"}]}]}"#.utf8)) }
        do {
            _ = try await client().complete(system: "translate", user: "text", settings: settings, key: "test-key")
            XCTFail("Truncated output must not be marked complete")
        } catch { XCTAssertTrue(error is AppError) }
    }
    func testGeminiUploadUsesInteractionsAndDeletesAfterFailure() async throws {
        defer { StubProtocol.headers = [:] }
        for (completed, chosen, sent) in [(true, nil, "gemini-transcribe-1"), (false, nil, "gemini-transcribe-1"),
                                          (true, "gemini-3.5-transcribe", "gemini-3.5-transcribe"), (false, "gemini-3.5-transcribe", "gemini-3.5-transcribe")] {
            var deleted = false
            StubProtocol.headers = ["x-goog-upload-url": "https://generativelanguage.googleapis.com/upload/fixture?upload_id=test"]
            StubProtocol.handler = { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
                switch request.url!.path {
                case "/upload/v1beta/files":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Upload-Protocol"), "resumable")
                    return (200, Data("{}".utf8))
                case "/upload/fixture":
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Upload-Command"), "upload, finalize")
                    return (200, Data(#"{"file":{"name":"files/fixture","uri":"https://generativelanguage.googleapis.com/v1beta/files/fixture","state":"ACTIVE"}}"#.utf8))
                case "/v1beta/interactions":
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: self.requestBody(request)) as? [String: Any])
                    XCTAssertEqual(body["model"] as? String, sent)
                    let config = (body["generation_config"] as? [String: Any])?["transcription_config"] as? [String: Any]
                    XCTAssertEqual(config?["language_codes"] as? [String], ["cmn-Hans-CN"])
                    XCTAssertEqual(config?["custom_vocabulary"] as? [String], ["Altranscribe"])
                    let status = completed ? "completed" : "incomplete"
                    return (200, try JSONSerialization.data(withJSONObject: ["status": status, "steps": [["type": "model_output", "content": [["type": "text", "text": "Hello"]]]]]))
                case "/v1beta/files/fixture":
                    XCTAssertEqual(request.httpMethod, "DELETE"); deleted = true
                    return (200, Data("{}".utf8))
                default: XCTFail("Unexpected API route"); return (500, Data())
                }
            }
            var settings = AppSettings(); settings.speechProvider = .gemini; settings.sourceLanguage = "zh"
            settings.geminiFileModel = chosen; settings.vocabulary = "Altranscribe"
            do {
                let lines = try await client().transcribe(AudioChunk(samples: [0], start: 0), settings: settings, key: "test-key")
                XCTAssertTrue(completed); XCTAssertEqual(lines.first?.text, "Hello")
            } catch { XCTAssertFalse(completed) }
            XCTAssertTrue(deleted, "Both success and failure must delete uploaded audio")
        }
    }
    func testTextModelOverridesRouteToSelectedProviderAndPersist() async throws {
        for provider in TextProvider.allCases where provider != .apple {
            var settings = AppSettings(); settings.textProvider = provider
            settings.textBaseURL = "https://api.openai.com/v1"
            settings.textModel = try XCTUnwrap(settings.textModelPresets.first)
            let selected = try XCTUnwrap(settings.textModelPresets.last)
            settings.textModelOverride = " \(selected) "
            let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(restored, settings)
            StubProtocol.handler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: self.requestBody(request)) as? [String: Any])
                switch provider {
                case .apple: XCTFail("The on-device provider must not send an API request"); return (500, Data())
                case .compatible:
                    XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
                    XCTAssertEqual(body["model"] as? String, selected)
                    XCTAssertNil(body["temperature"])
                    XCTAssertEqual(body["store"] as? Bool, false)
                    return (200, Data(#"{"status":"completed","error":null,"output":[{"type":"message","content":[{"type":"output_text","text":"translation"}]}]}"#.utf8))
                case .gemini:
                    XCTAssertEqual(request.url?.path, "/v1beta/interactions")
                    XCTAssertEqual(body["model"] as? String, selected)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
                    return (200, Data(#"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"translation"}]}]}"#.utf8))
                case .anthropic:
                    XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
                    XCTAssertEqual(body["model"] as? String, selected)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
                    XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"))
                    return (200, Data(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"translation"}]}"#.utf8))
                }
            }
            let output = try await client().translate("Hello", sourceLanguage: "en", context: "", settings: restored, key: "test-key")
            XCTAssertEqual(output, "translation")
            settings.textModelOverride = nil
            XCTAssertEqual(settings.effectiveTextModel, settings.textModel)
        }
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any])
        old.removeValue(forKey: "speechModelOverride"); old.removeValue(forKey: "textModelOverride")
        old["speechProvider"] = "compatible"; old["speechModel"] = "custom-speech"
        old["textModel"] = "custom-text"
        let migrated = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(migrated.effectiveSpeechModel, "custom-speech")
        XCTAssertEqual(migrated.effectiveTextModel, "custom-text")
        XCTAssertNil(migrated.speechModelOverride); XCTAssertNil(migrated.textModelOverride)
    }
    func testAPIFailureDoesNotExposeProviderBodyOrRetry() async throws {
        var calls = 0
        StubProtocol.handler = { _ in calls += 1; return (401, Data(#"{"error":{"message":"secret-key and transcript"}}"#.utf8)) }
        var settings = AppSettings(); settings.textModel = "model"
        do {
            _ = try await client().complete(system: "test", user: "input", settings: settings, key: "test-key")
            XCTFail("Expected authentication failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("401"))
            XCTAssertFalse(error.localizedDescription.contains("secret-key"))
        }
        XCTAssertEqual(calls, 1)
    }
    func testSummaryUsesCapturedInterfaceLanguageInsteadOfTranslationTarget() async throws {
        var settings = AppSettings(); settings.textModel = "test-model"; settings.targetLanguage = "ja"
        for language in ["en", "zh"] {
            StubProtocol.handler = { request in
                let data: Data
                if let body = request.httpBody { data = body }
                else {
                    let stream = try XCTUnwrap(request.httpBodyStream)
                    stream.open(); defer { stream.close() }
                    var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        body.append(contentsOf: buffer.prefix(count))
                    }
                    data = body
                }
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
                XCTAssertTrue(messages[0]["content"]!.contains("factually in \(language)."))
                XCTAssertFalse(messages[0]["content"]!.contains("factually in ja."))
                return (200, Data(#"{"choices":[{"message":{"content":"{\"title\":\"Title\",\"summary\":\"Summary\"}"},"finish_reason":"stop"}]}"#.utf8))
            }
            let output = try await client().summarize("Transcript", language: language, settings: settings, key: "")
            XCTAssertEqual(output.summary, "Summary")
        }
    }
}

final class SummaryReplyTests: XCTestCase {
    func testASummaryIsReadOutOfWhateverSurroundsIt() {
        // The object that was asked for, as the model was told to return it.
        var reply = APIClient.summary(from: #"{"title":"Solar Panels","summary":"How panels make electricity."}"#)
        XCTAssertEqual(reply.title, "Solar Panels")
        XCTAssertEqual(reply.summary, "How panels make electricity.")
        // In a code fence of any spelling, with a sentence before and after.
        reply = APIClient.summary(from: "Here is the summary:\n```JSON\n{\"title\": \"T\", \"summary\": \"S\"}\n```\nLet me know if you need more.")
        XCTAssertEqual(reply.title, "T")
        XCTAssertEqual(reply.summary, "S")
        // Key points as a list, and a field nobody asked for.
        reply = APIClient.summary(from: #"{"title":"T","summary":["First point.","Second point."],"confidence":0.9}"#)
        XCTAssertEqual(reply.title, "T")
        XCTAssertEqual(reply.summary, "First point.\nSecond point.")
        // Braces inside the text do not end the object early.
        reply = APIClient.summary(from: #"{"summary":"Use {braces} freely."}"#)
        XCTAssertNil(reply.title)
        XCTAssertEqual(reply.summary, "Use {braces} freely.")
        // A reply that is not the object is the summary itself, as before.
        for plain in ["Plain text summary.", "{not json}", #"{"title":"Only a title"}"#, #"{"summary":""}"#, ""] {
            reply = APIClient.summary(from: plain)
            XCTAssertNil(reply.title, plain)
            XCTAssertEqual(reply.summary, plain)
        }
    }
}

final class MediaTests: XCTestCase, @unchecked Sendable {
    func testQuietFileGainPreservesSamplesTimingAndLoudPassages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let boosted = MediaDecoder(boostQuietAudio: true)
        func decode(_ decoder: MediaDecoder) async throws -> [AudioChunk] {
            _ = try await decoder.open(url)
            var chunks: [AudioChunk] = []
            while let chunk = try await decoder.next() { chunks.append(chunk) }
            await decoder.cancel()
            return chunks
        }
        // Twenty-one seconds, so the last chunk is a partial one.
        let quiet = (0..<336_000).map { Float(sin(Double($0) * 0.03)) * 0.003 }
        var knock = quiet
        knock[330_000] = 0.7
        var loudPassage = quiet
        for index in 300_000..<316_000 { loudPassage[index] = Float(sin(Double(index) * 0.03)) * 0.6 }
        let cases: [(name: String, samples: [Float], gain: ClosedRange<Float>)] = [
            ("quiet", quiet, 17.78...17.79),
            // One loud sample is not the recording's level: it is rounded off, and the speech is still raised.
            ("quiet with a knock", knock, 17.78...17.79),
            ("a little quiet", quiet.map { $0 * 25 }, 6.4...6.7),
            // A second of loud speech near the end is: the whole file is read before any of it is raised.
            ("quiet with a loud passage", loudPassage, 1...1),
            ("ordinary", quiet.map { $0 * 200 }, 1...1),
            ("silent", [Float](repeating: 0, count: 16_000), 1...1)
        ]
        for (name, samples, gain) in cases {
            let data = WaveEncoder.encode(samples)
            try data.write(to: url)
            let original = try await decode(MediaDecoder())
            let enhanced = try await decode(boosted)
            XCTAssertEqual(enhanced.map(\.start), original.map(\.start), name)
            XCTAssertEqual(enhanced.map { $0.samples.count }, original.map { $0.samples.count }, name)
            let before = original.flatMap(\.samples), after = enhanced.flatMap(\.samples)
            if gain == 1...1 {
                XCTAssertEqual(after, before, "\(name) must stay unchanged")
            } else {
                let ratio = after[100] / before[100]
                XCTAssertTrue(gain.contains(ratio), "\(name): gain \(ratio)")
                XCTAssertEqual(after[330_100], before[330_100] * ratio, accuracy: 0.00001,
                               "\(name): one gain across chunks, including the final partial chunk")
                XCTAssertLessThanOrEqual(after.map(abs).max()!, 1, "\(name): nothing passes full scale")
                if name == "quiet with a knock" {
                    XCTAssertGreaterThan(abs(after[330_000]), QuietAudioLevel.knee)
                    XCTAssertEqual(after[329_999], before[329_999] * ratio, accuracy: 0.00001, "Only the knock is rounded off")
                } else {
                    XCTAssertLessThanOrEqual(after.map(abs).max()!, QuietAudioLevel.target * 1.03, name)
                }
            }
            XCTAssertEqual(try Data(contentsOf: url), data, "Enhancement must not rewrite the source")
        }
        // The level is the one all but a thousandth of the samples stay below, to a quarter of a decibel.
        var level = QuietAudioLevel()
        XCTAssertEqual(level.gain, 1, "Nothing measured")
        level.measure([Float](repeating: 0.01, count: 9_990) + [Float](repeating: 0.9, count: 10))
        XCTAssertEqual(level.level, 0.01, accuracy: 0.0004)
        level.measure([Float](repeating: 0.9, count: 10))
        XCTAssertEqual(level.level, 0.9, accuracy: 0.03, "More than a thousandth of the samples are loud now")
        // Above the knee a raised sample approaches full scale without reaching it, and keeps its sign.
        let rounded = QuietAudioLevel.raise([0.04, 0.05, -0.05, 0.5, -3][...], by: 17)
        XCTAssertEqual(rounded[0], 0.68, accuracy: 0.0001)
        XCTAssertTrue(rounded[1] > 0.8 && rounded[1] < 0.85)
        XCTAssertEqual(rounded[2], -rounded[1])
        XCTAssertTrue(rounded[3] > rounded[1] && rounded[3] <= 1)
        XCTAssertTrue(rounded[4] <= -rounded[3] && rounded[4] >= -1)
    }

    func testDecodePreservesFinalPartialChunk() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = (0..<336_000).map { Float(sin(Double($0) * 0.03) * 0.1) }
        try WaveEncoder.encode(samples).write(to: url)
        let decoder = MediaDecoder()
        let duration = try await decoder.open(url)
        XCTAssertEqual(duration, 21, accuracy: 0.02)
        let first = try await decoder.next()
        let final = try await decoder.next()
        let end = try await decoder.next()
        XCTAssertEqual(first?.samples.count, 320_000)
        XCTAssertEqual(final?.samples.count, 16_000)
        XCTAssertEqual(final?.start, 20)
        XCTAssertNil(end)
        await decoder.cancel()
    }

    func testDecodeStereo48kHzIntoMono16kHz() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<48_000 {
            buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.03) * 0.2)
            buffer.floatChannelData![1][i] = buffer.floatChannelData![0][i]
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let decoder = MediaDecoder()
        _ = try await decoder.open(url)
        let chunk = try await decoder.next()
        // AVAssetReader's resampler can trim a few filter-delay samples at EOF.
        XCTAssertEqual(chunk?.duration ?? 0, 1, accuracy: 0.001)
        XCTAssertGreaterThan(chunk?.samples.map(abs).max() ?? 0, 0.1)
        await decoder.cancel()
    }

    func testDecodeMovieWithDelayedAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("source.wav")
        try WaveEncoder.encode([Float](repeating: 0.1, count: 32_000)).write(to: wav)
        let asset = AVURLAsset(url: wav)
        let source = try await asset.loadTracks(withMediaType: .audio)[0]
        let composition = AVMutableComposition()
        let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 16_000)), of: source, at: CMTime(seconds: 3, preferredTimescale: 16_000))
        let movie = folder.appendingPathComponent("delayed.mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        try await exporter.export(to: movie, as: .mov)
        let decoder = MediaDecoder()
        _ = try await decoder.open(movie)
        let chunk = try await decoder.next()
        let decoded = try XCTUnwrap(chunk)
        let onset = try XCTUnwrap(decoded.samples.firstIndex { abs($0) > 0.05 })
        // Some containers materialize the edit-list gap as silence; both representations must align.
        XCTAssertEqual(decoded.start + Double(onset) / 16_000, 3, accuracy: 0.02)
        XCTAssertEqual(decoded.start + decoded.duration, 5, accuracy: 0.02)
        await decoder.cancel()
    }

    func testRealLocalWhisperPipeline() async throws {
        guard let path = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_MODEL"],
              let audio = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_AUDIO"] else {
            throw XCTSkip("Set ALTRANSCRIBE_TEST_MODEL and ALTRANSCRIBE_TEST_AUDIO to run local inference.")
        }
        let whisper = NativeWhisper()
        try await whisper.load(model: path, useGPU: true)
        let decoder = MediaDecoder()
        _ = try await decoder.open(URL(fileURLWithPath: audio))
        var segments: [TranscriptSegment] = []
        while let chunk = try await decoder.next() {
            segments += try await whisper.transcribe(chunk, language: "en", vocabulary: "")
        }
        await whisper.unload()
        await decoder.cancel()
        let text = segments.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(text.contains("ask not"), text)
        XCTAssertTrue(text.contains("country"), text)
        XCTAssertTrue(segments.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
    }
}
