import XCTest
@testable import AltranscribeCore

final class LineTranslationTests: XCTestCase {
    private let line = "Where the ones stop is the dividing line, and it is not an address of its own."
    private let translation = "一停止写1的地方就是分界线，它本身并不是一个地址。"

    func testExtractsOnlyTheTranslatedLineAndPreservesSourceFormatting() {
        func taken(_ reply: String) -> String? {
            LineTranslation.translation(in: reply, of: line, target: "zh")
        }
        XCTAssertEqual(taken("Here is the line.\n<translation>\(translation)</translation>\nDone."), translation)
        XCTAssertEqual(taken("<TRANSLATION>\(translation)"), translation)
        XCTAssertEqual(taken("以下是翻译：\n\(translation)"), translation)
        XCTAssertEqual(taken("“\(translation)”"), translation)
        XCTAssertEqual(LineTranslation.translation(in: "“好的。”", of: "“Okay.”", target: "zh"), "“好的。”")
        XCTAssertEqual(LineTranslation.translation(in: "第一行\n第二行", of: "First line\nSecond line", target: "zh"), "第一行\n第二行")
        XCTAssertEqual(LineTranslation.translation(in: "It is where the ones stop,\nnot an address.", of: translation, target: "en", lenient: true),
                       "It is where the ones stop, not an address.")
    }

    func testRepliesThatAreNotTheLinesTranslationAreRefused() {
        func taken(_ reply: String, of source: String? = nil) -> String? {
            LineTranslation.translation(in: reply, of: source ?? line, target: "zh")
        }
        let earlierTranslated = "所以地址被分成网络部分和主机部分。掩码告诉你分界在哪里。先写一串1，再写一串0。"
        XCTAssertNil(taken("<translation>\(earlierTranslated)</translation>\n<translation>\(translation)</translation>"))
        XCTAssertNil(taken(earlierTranslated, of: "We have two examples."), "Another line's translation under a short line")
        XCTAssertNil(taken("<source>\(line)</source>"))
        XCTAssertNil(taken("<previous>Context.</previous><translation>\(translation)</translation>"))
        XCTAssertNil(taken("<translation>  </translation>"))
        // The wrong language, in both directions.
        XCTAssertNil(taken("The place where the ones stop is the dividing line; it is not an address of its own."))
        XCTAssertNil(LineTranslation.translation(in: "一停止写1的地方就是分界线，它本身并不是一个地址。", of: "一停止写一的地方就是分界线，它本身并不是一个地址。", target: "en"))
        // A few words for a whole paragraph.
        let paragraph = String(repeating: "The mask tells you where the split is, so read it bit by bit. ", count: 4)
        XCTAssertNil(taken("好的。", of: paragraph))
    }

    func testShortLinesNamesAndNumbersPass() {
        XCTAssertEqual(LineTranslation.translation(in: "嗯", of: "Um", target: "zh"), "嗯")
        XCTAssertEqual(LineTranslation.translation(in: "Altranscribe 2.0", of: "Altranscribe 2.0", target: "zh"), "Altranscribe 2.0")
        XCTAssertEqual(LineTranslation.translation(in: "255.255.255.0", of: "255.255.255.0", target: "ja"), "255.255.255.0")
        XCTAssertEqual(LineTranslation.translation(in: "<translation>그 지점이 경계선입니다.</translation>", of: "That point is the dividing line.", target: "ko"), "그 지점이 경계선입니다.")
        XCTAssertNil(LineTranslation.translation(in: "那个点就是分界线。", of: "That point is the dividing line.", target: "ko"))
    }
}

/// The request for one line, and what happens to a reply that is not its translation.
final class LineTranslationRequestTests: XCTestCase, @unchecked Sendable {
    private final class Stub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            do {
                let (status, data) = try Self.handler!(request)
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
        override func stopLoading() {}
    }
    private func client() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return APIClient(session: URLSession(configuration: configuration))
    }
    /// The system and user texts of an Anthropic Messages request.
    private func texts(_ request: URLRequest) throws -> (system: String, user: String) {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1, "The reply is not started for the model: current models refuse a prefilled turn")
        XCTAssertNil(object["temperature"]); XCTAssertNil(object["top_p"])
        return (try XCTUnwrap(object["system"] as? String), try XCTUnwrap(messages[0]["content"] as? String))
    }
    private func reply(_ text: String) throws -> (Int, Data) {
        (200, try JSONSerialization.data(withJSONObject: ["stop_reason": "end_turn", "content": [["type": "text", "text": text]]]))
    }
    private var settings: AppSettings {
        var settings = AppSettings()
        settings.textProvider = .anthropic; settings.textModel = "claude-haiku-5-5"
        settings.targetLanguage = "zh"; settings.vocabulary = "CIDR, 子网掩码"
        return settings
    }
    private let earlier = "The mask tells you where that split is.\nYou write a run of ones and then a run of zeros."
    private let line = "Where the ones stop is the dividing line, and it is not an address of its own."
    private let translation = "一停止写1的地方就是分界线，它本身并不是一个地址。"

    func testLineRequestsDoNotSendUnapprovedTermsOrRetryRateLimits() async throws {
        defer { Stub.handler = nil }
        var calls = 0
        var configuration = settings
        configuration.speechProvider = .cohere
        configuration.vocabulary = "PRIVATE-ASR-TERM, 会议代号"
        Stub.handler = { request in
            calls += 1
            let submitted = try self.texts(request)
            for term in configuration.vocabularyTerms {
                XCTAssertFalse(submitted.system.contains(term))
                XCTAssertFalse(submitted.user.contains(term))
            }
            return (429, Data("{}".utf8))
        }
        do {
            _ = try await client().translate(line, sourceLanguage: "en", context: earlier, settings: configuration, key: "test-key")
            XCTFail("Expected a rate limit")
        } catch let error as AppError {
            XCTAssertTrue(error.localizedDescription.contains("429"))
        }
        let same = try await client().translate("已经是中文。", sourceLanguage: "zh", context: "", settings: configuration, key: "test-key")
        XCTAssertEqual(same, "已经是中文。")
        XCTAssertEqual(calls, 1, "No retry and no request for a line in the target language")
    }

    func testALineIsAskedForAgainOnItsOwnWhenTheReplyIsNotItsTranslation() async throws {
        var users: [String] = []
        defer { Stub.handler = nil }
        Stub.handler = { request in
            let (system, user) = try self.texts(request)
            XCTAssertTrue(system.contains("Simplified Chinese") && system.contains("CIDR") && system.contains("子网掩码"))
            XCTAssertFalse(system.contains("run of ones"))
            users.append(user)
            // Context echoed in the first reply must be discarded, not shown under this line.
            return try self.reply(users.count == 1
                ? "掩码告诉你分界在哪里。\n\n先写一串1，再写一串0。\n\n\(self.translation)"
                : "<translation>一停止写1的地方就是分界线，\n它本身并不是一个地址。</translation>")
        }
        let output = try await client().translate(line, sourceLanguage: "en", context: earlier, settings: settings,
                                                  key: "test-key", vocabulary: settings.vocabularyTerms)
        XCTAssertEqual(output, translation)
        let source = "<source>\n\(line)\n</source>"
        XCTAssertEqual(users, ["<previous>\n\(earlier)\n</previous>\n\(source)", source])
    }

    func testAReplyThatIsNeverATranslationIsAnErrorAndNotText() async throws {
        defer { Stub.handler = nil }
        var calls = 0
        Stub.handler = { _ in
            calls += 1
            return try self.reply("I can't see any text to translate. You only provided the previous context, which contains a passage of English and no explicit text to translate.")
        }
        do {
            _ = try await client().translate(line, sourceLanguage: "en", context: earlier, settings: settings, key: "test-key")
            XCTFail("A remark about the request must not be shown as the line's translation")
        } catch let error as AppError {
            XCTAssertEqual(error.message.key, "The text model did not return a translation of this line. The original text was saved; translate it again from Library.")
        }
        XCTAssertEqual(calls, 2)
        // Without earlier lines there is nothing to leave out, so the line is asked for once.
        calls = 0
        do { _ = try await client().translate(line, sourceLanguage: "en", context: "", settings: settings, key: "test-key"); XCTFail("Expected an error") }
        catch is AppError { }
        XCTAssertEqual(calls, 1)
    }
}
