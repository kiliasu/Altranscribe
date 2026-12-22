import SwiftUI
import Testing
@testable import Altranscribe
import AltranscribeCore

/// Who does a session's work, as the capsule and the session's page say it.
@MainActor struct ModelChainTests {
    /// Settings that translate into Chinese, by the speech model itself or through an LLM.
    private func settings(_ engine: SpeechProvider = .gemini, llm: TextService? = nil, target: String? = "zh") -> AppSettings {
        var settings = AppSettings()
        settings.speechProvider = engine
        settings.translate = target != nil
        settings.targetLanguage = target ?? "zh"
        if let llm {
            settings.cloudDirectTranslation = false
            settings.switchTextService(to: llm)
        }
        return settings
    }
    private let chinese = AppModel.languageName("zh"), english = AppModel.languageName("en")

    @Test func aSpeechModelThatTranslatesLeadsStraightToTheLanguage() {
        let chain = ModelChain(settings())
        #expect(chain.forms() == [[.model("Gemini"), .language(chinese)], [.model("Gemini")]])
        #expect(chain.titles == ["Gemini → " + chinese, "Gemini"])
        #expect(ModelChain(settings(.compatible)).forms().first == [.model("OpenAI"), .language(chinese)])
    }

    @Test func anLLMStandsBetweenAndStaysWhenTheLanguageGoes() {
        let chain = ModelChain(settings(llm: .anthropic))
        #expect(chain.forms() == [[.model("Gemini"), .model("Claude"), .language(chinese)], [.model("Gemini"), .model("Claude")]])
        #expect(chain.titles == ["Gemini → Claude → " + chinese, "Gemini → Claude"])
        // Apple Speech never translates by itself, whatever was chosen for the others.
        var apple = settings(.appleSpeech)
        apple.switchTextService(to: .openAI)
        #expect(ModelChain(apple).forms().last == [.model(L("Apple Speech")), .model("OpenAI")])
    }

    @Test func withoutATranslationTheSpeechModelStandsAloneOrBesideTheLanguageChosen() {
        let chain = ModelChain(settings(llm: .anthropic, target: nil))
        #expect(chain.forms() == [[.model("Gemini")]])
        #expect(chain.forms(heard: english) == [[.model("Gemini"), .heard(english)], [.model("Gemini")]])
        // A translation leaves no room for the language heard.
        #expect(ModelChain(settings()).forms(heard: english).first == [.model("Gemini"), .language(chinese)])
    }

    @Test func everyLLMGoesByTheNameItIsKnownBy() {
        func translator(_ engine: SpeechProvider, _ llm: TextService) -> ModelChain.Part? { ModelChain(settings(engine, llm: llm)).forms().last?.last }
        #expect(translator(.gemini, .anthropic) == .model("Claude"))
        #expect(translator(.gemini, .openAI) == .model("OpenAI"))
        #expect(translator(.compatible, .gemini) == .model("Gemini"))
        #expect(translator(.gemini, .appleIntelligence) == .model(L("Apple Intelligence")))
        #expect(translator(.gemini, .custom) == .model(L("Custom Server")))
        // Of the same service as the speech model it would only repeat the name.
        #expect(translator(.gemini, .gemini) == .model("LLM"))
        #expect(translator(.compatible, .openAI) == .model("LLM"))
    }

    @Test func theModelsAreTheOnesThatWouldReallyRun() {
        #expect(ModelChain(settings()).models == ["gemini-4-live-translate"])
        #expect(ModelChain(settings(.compatible)).models == ["gpt-realtime-translate"])
        #expect(ModelChain(settings(target: nil)).models == ["gemini-transcribe-live-1"])
        #expect(ModelChain(settings(llm: .anthropic)).models == ["gemini-transcribe-live-1", TextModelPresets.anthropic[0]])
        var chosen = settings(llm: .gemini)
        chosen.geminiLiveModel = "gemini-3.5-transcribe-live"
        chosen.textModel = "gemini-4-argon"
        #expect(ModelChain(chosen).models == ["gemini-3.5-transcribe-live", "gemini-4-argon"])
        // A server of one's own with no model yet goes by its name; Apple's models have no other than the chain's.
        #expect(ModelChain(settings(llm: .custom)).models == ["gemini-transcribe-live-1", L("Custom Server")])
        #expect(!ModelChain(settings(.appleSpeech, llm: .appleIntelligence)).namesModels)
        #expect(ModelChain(settings(.appleSpeech, llm: .anthropic)).models == [L("Apple Speech"), TextModelPresets.anthropic[0]])
        // The menu's, for the services not in use too: the way of translating decides.
        #expect(settings().liveModel(of: .compatible) == "gpt-realtime-translate")
        #expect(settings(llm: .anthropic).liveModel(of: .compatible) == "gpt-live-transcribe")
        #expect(settings().liveModel(of: .appleSpeech) == nil)
    }

    @Test func voiceOverSaysItAsASentence() {
        let zh = InterfaceLanguage.current == .simplifiedChinese
        #expect(ModelChain(settings()).spoken == (zh ? "Gemini 转写并翻译为中文" : "Gemini transcribes and translates into Chinese"))
        #expect(ModelChain(settings(llm: .anthropic)).spoken
            == (zh ? "Gemini 转写，Claude 翻译为中文" : "Gemini transcribes, Claude translates into Chinese"))
        #expect(ModelChain(settings(llm: .gemini)).spoken
            == (zh ? "Gemini 转写，Gemini LLM 翻译为中文" : "Gemini transcribes, Gemini LLM translates into Chinese"))
        #expect(ModelChain(settings(target: nil)).spoken == (zh ? "Gemini 转写" : "Gemini transcribes"))
    }

    /// The capsule's words in the room an iPhone's bottom row leaves them — 440, 402, 375 and 320 points across — at
    /// the standard size and the largest a bar takes: both models by their whole names on a line, or one over the other,
    /// where only the longest names are cut short.
    @Test(arguments: [133, 114, 100.5, 73] as [CGFloat], [DynamicTypeSize.large, .xxLarge])
    func theLLMIsSeenInEveryRoomThereIs(room: CGFloat, size: DynamicTypeSize) {
        func label(_ settings: AppSettings, heard: String? = nil) -> CGSize {
            let words = PairLabel(chain: ModelChain(settings), from: heard, warns: false, room: room).lineLimit(1).dynamicTypeSize(size)
            return UIHostingController(rootView: words).sizeThatFits(in: CGSize(width: 1_000, height: 1_000))
        }
        func width(_ name: String, _ style: UIFont.TextStyle = .subheadline) -> CGFloat {
            let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size)))
            return (name as NSString).size(withAttributes: [.font: font]).width
        }
        let alone = label(settings(target: nil))
        for llm in [TextService.anthropic, .openAI, .gemini, .appleIntelligence, .custom] {
            let chain = ModelChain(settings(llm: llm)), both = label(settings(llm: llm))
            let names = (chain.forms().last ?? []).map { width($0.name) }.reduce(0, +)
            #expect(both.width <= room + 0.5)
            if both.height > alone.height + 0.5 {
                // The LLM's after its arrow, at the least size words are set in.
                let whole = width(chain.forms().last?.last?.name ?? "", .footnote) * Fit.least
                if whole + Space.x16 <= room { #expect(both.width >= whole, "\(chain.titles[0]): \(both), whole \(whole)") }
                else { #expect([.appleIntelligence, .custom].contains(llm), "\(chain.titles[0]) is cut short in \(room)") }
            } else {
                #expect(both.width >= names * (Fit.steps.last ?? 1) + Space.x16, "\(chain.titles[0]): \(both), names \(names)")
            }
        }
        #expect(label(settings()).width <= room + 0.5)
        // The language heard is there in its full size or not at all.
        let heard = label(settings(target: nil), heard: "Portuguese")
        #expect(heard == alone || heard.width >= width("Gemini") + width("Portuguese") + Space.x16)
    }

    @Test func everyStringOfTheAppIsInBothLanguages() throws {
        func table(_ language: InterfaceLanguage) throws -> [String: String] {
            let url = try #require(Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language.rawValue))
            return try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        }
        let english = try table(.english), chinese = try table(.simplifiedChinese)
        #expect(Set(english.keys) == Set(chinese.keys))
        func blanks(_ text: String) -> Int { text.components(separatedBy: "%@").count }
        for (key, value) in english { #expect(blanks(value) == blanks(chinese[key] ?? ""), "\(key)") }
    }
}

/// The model a transcript says its translation is by.
@MainActor struct TranslationModelTests {
    /// Answers in place of a server of one's own: its models when asked for them, one translation for any line.
    private final class Server: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let answer: [String: Any] = request.httpMethod == "GET" ? ["data": [["id": "first"], ["id": "second"]]]
                : ["choices": [["message": ["content": "<translation>你好。</translation>"], "finish_reason": "stop"]]]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// An app whose LLM is that server, with one finished transcript of two lines into Chinese.
    private func app(_ change: (inout TranscriptRecord) -> Void) throws -> (model: AppModel, id: UUID, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = AppPaths(root: root, recordings: root.appendingPathComponent("Recordings", isDirectory: true))
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "en", speechModel: "gemini-transcribe-live-1")
        record.status = .completed
        record.targetLanguage = "zh"
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello."), TranscriptSegment(start: 1, end: 2, text: "Welcome.")]
        change(&record)
        try RecordStore(paths: paths).save(record)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Server.self]
        let model = AppModel(paths: paths, api: APIClient(session: URLSession(configuration: configuration), keylessServers: true))
        model.settings.switchTextService(to: .custom)
        model.settings.textBaseURL = "http://127.0.0.1:9/v1"
        model.settings.textModel = "first"
        return (model, record.id, root)
    }

    private func saved(_ root: URL) throws -> TranscriptRecord? { try RecordStore(paths: AppPaths(root: root)).load().records.first }

    @Test func theFirstTranslationNamesItsModelAndLinesCompletedLaterDoNot() async throws {
        let (model, id, root) = try app { _ in }
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.records.first?.translationModel == nil)
        await model.completeTranslation(id)
        #expect(model.records.first?.segments.map(\.translation) == ["你好。", "你好。"])
        #expect(model.records.first?.translationModel == "first")
        #expect(try saved(root)?.translationModel == "first")
        // Another LLM fills in what is missing later: the transcript stays the first one's.
        let (later, other, folder) = try app { record in
            record.segments[0].translation = "您好。"
            record.translationModel = "gemini-4-live-translate"
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        await later.completeTranslation(other)
        #expect(later.records.first?.segments.map(\.translation) == ["您好。", "你好。"])
        #expect(later.records.first?.translationModel == "gemini-4-live-translate")
    }

    @Test func anOlderTranscriptsModelStaysUnknownWhenItIsCompleted() async throws {
        let (model, id, root) = try app { $0.segments[0].translation = "您好。" }
        defer { try? FileManager.default.removeItem(at: root) }
        await model.completeTranslation(id)
        #expect(model.records.first?.segments.last?.translation == "你好。")
        #expect(model.records.first?.translationModel == nil)
    }

    @Test func anotherLanguageBringsItsOwnModel() async throws {
        let (model, id, root) = try app { record in
            for line in record.segments.indices { record.segments[line].translation = "您好。" }
            record.translationModel = "gemini-4-live-translate"
        }
        defer { try? FileManager.default.removeItem(at: root) }
        model.settings.textModel = "second"
        model.translate(id, into: "ja")
        for _ in 0..<200 where model.records.first?.targetLanguage != "ja" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.records.first?.targetLanguage == "ja")
        #expect(model.records.first?.translationModel == "second")
        for _ in 0..<100 where try saved(root)?.translationModel != "second" { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try saved(root)?.translationModel == "second")
    }

    @Test func aSessionTranslatedAsItIsHeardIsItsOwnModels() {
        var record = TranscriptRecord(title: "Lecture", source: .microphone, language: "auto", speechModel: "gemini-4-live-translate")
        record.segments = [TranscriptSegment(start: 0, end: 1, text: "Hello.")]
        // A stretch heard before the connection was there: the LLM's lines came first.
        record.translated(by: "claude-sonnet-5-5")
        #expect(record.translationModel == "claude-sonnet-5-5")
        record.segments[0].translation = "你好。"
        // What the speech model hears changes nothing yet; its first translation does, while its line still grows.
        var transcript = LiveTranscript(direct: "gemini-4-live-translate")
        var line = TranscriptSegment(start: 2, end: 3, text: "Welcome.")
        let stream = UUID()
        _ = transcript.apply([], partial: line, directLine: .continuous(stream), to: &record, provider: .gemini)
        #expect(record.translationModel == "claude-sonnet-5-5")
        line.translation = "欢迎。"
        _ = transcript.apply([], partial: line, directLine: .continuous(stream), to: &record, provider: .gemini)
        #expect(record.translationModel == "gemini-4-live-translate")
        // And one after it leaves the session's.
        record.translated(by: "claude-sonnet-5-5")
        #expect(record.translationModel == "gemini-4-live-translate")
        // A session that only listens says nothing about who translates.
        var listening = LiveTranscript(direct: nil), other = TranscriptRecord(title: "Lecture", source: .microphone, language: "auto", speechModel: "gemini-transcribe-live-1")
        _ = listening.apply([line], partial: nil, to: &other, provider: .gemini)
        #expect(other.translationModel == nil)
    }
}
