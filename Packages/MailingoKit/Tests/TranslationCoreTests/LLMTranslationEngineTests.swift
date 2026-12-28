import Foundation
import XCTest
import EmailCore

@testable import TranslationCore

/// LLM 引擎的单元测试。不碰真实网络：URLProtocol stub 假装服务商。
///
/// 重点钉住四条契约：
/// 1. 按 id 对账（不依赖返回顺序），缺失片段回退原文；
/// 2. 429/5xx/坏 JSON 重试一次，仍失败才抛；
/// 3. 401/403 等鉴权错误不重试、原样抛出；
/// 4. 缓存命名空间 id 随 host/模型变化。
final class LLMTranslationEngineTests: XCTestCase {

    // MARK: - URLProtocol stub

    private final class StubURLProtocol: URLProtocol {

        private static let lock = NSLock()
        private static var queue: [Result<(HTTPURLResponse, Data), Error>] = []
        private static var requestCount = 0
        private static var lastRequest: URLRequest?
        private static var recordedBodies: [[String: Any]] = []

        static func enqueue(_ result: Result<(HTTPURLResponse, Data), Error>) {
            lock.lock(); defer { lock.unlock() }
            queue.append(result)
        }
        static var count: Int {
            lock.lock(); defer { lock.unlock() }
            return requestCount
        }
        static var lastURLRequest: URLRequest? {
            lock.lock(); defer { lock.unlock() }
            return lastRequest
        }
        static var requestBodies: [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            return recordedBodies
        }
        static func reset() {
            lock.lock(); defer { lock.unlock() }
            queue = []
            requestCount = 0
            lastRequest = nil
            recordedBodies = []
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let bodyData: Data? = {
                if let body = request.httpBody { return body }
                guard let stream = request.httpBodyStream else { return nil }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return data
            }()

            Self.lock.lock()
            Self.requestCount += 1
            Self.lastRequest = request
            if let bodyData,
               let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                Self.recordedBodies.append(json)
            }
            let result = Self.queue.isEmpty
                ? Result<(HTTPURLResponse, Data), Error>.failure(URLError(.unsupportedURL))  // 队列空 = 测试没写对
                : Self.queue.removeFirst()
            Self.lock.unlock()

            switch result {
            case .success(let (response, data)):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    // MARK: - 夹具

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        LLMTranslationEngine.resetCompatibilityCache()
    }

    private func makeEngine(
        baseURL: String = "https://api.deepseek.com",
        model: String = "deepseek-flash",
        apiKey: String = "test-key",
        thinkingEnabled: Bool = false
    ) -> LLMTranslationEngine {
        var configuration = LLMTranslationConfiguration(
            baseURL: URL(string: baseURL)!,
            apiKey: apiKey,
            model: model,
            thinkingEnabled: thinkingEnabled
        )
        configuration.timeout = 5
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [StubURLProtocol.self]
        return LLMTranslationEngine(
            configuration: configuration,
            session: URLSession(configuration: sessionConfiguration),
            retryDelay: 0.01
        )
    }

    private func makeSegment(id: Int, text: String) -> TranslationSegment {
        let html = "<p>\(text)</p>"
        let range = html.range(of: text)!
        return TranslationSegment(
            id: id,
            kind: .paragraph,
            sourceText: text,
            range: range,
            coreRange: range,
            ancestorTags: ["p"]
        )
    }

    private static func httpResponse(_ statusCode: Int, contentType: String? = nil) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        return HTTPURLResponse(
            url: URL(string: "https://stub.test")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers.isEmpty ? nil : headers
        )!
    }

    private static func sseBody(deltas: [String], finishReason: String = "stop") -> Data {
        var lines: [String] = [": keepalive"]
        for delta in deltas {
            let obj: [String: Any] = ["choices": [["delta": ["content": delta]]]]
            let json = String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
            lines.append("data: \(json)")
        }
        let endObj: [String: Any] = ["choices": [["delta": [:], "finish_reason": finishReason]]]
        let endJSON = String(decoding: try! JSONSerialization.data(withJSONObject: endObj), as: UTF8.self)
        lines.append("data: \(endJSON)")
        lines.append("data: [DONE]")
        lines.append("")
        return Data(lines.joined(separator: "\n").utf8)
    }

    private func enqueueSSE(deltas: [String], finishReason: String = "stop", statusCode: Int = 200) {
        StubURLProtocol.enqueue(.success((
            Self.httpResponse(statusCode, contentType: "text/event-stream; charset=utf-8"),
            Self.sseBody(deltas: deltas, finishReason: finishReason)
        )))
    }

    private static func completionBody(content: String) -> Data {
        let object: [String: Any] = ["choices": [["message": ["role": "assistant", "content": content]]]]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private static func translationsJSON(_ pairs: [(Int, String)]) -> String {
        let items = pairs.map { #"{"id":\#($0.0),"text":"\#($0.1)"}"# }.joined(separator: ",")
        return #"{"translations":[\#(items)]}"#
    }

    /// 把"模型返回 content"包装成一次成功的 HTTP 响并入队。
    private func enqueueCompletion(_ content: String, statusCode: Int = 200) {
        StubURLProtocol.enqueue(.success((Self.httpResponse(statusCode), Self.completionBody(content: content))))
    }

    /// 入队一次原始 HTTP 响应（模拟 429 / 鉴权失败等）。
    private func enqueueRaw(_ statusCode: Int) {
        StubURLProtocol.enqueue(.success((Self.httpResponse(statusCode), Data())))
    }

    /// 入队一次 OpenAI 标准格式的错误响应。
    private func enqueueAPIError(statusCode: Int, message: String, param: String? = nil, code: String? = nil) {
        var detail: [String: Any] = ["message": message]
        if let param { detail["param"] = param }
        if let code { detail["code"] = code }
        let data = try! JSONSerialization.data(withJSONObject: ["error": detail])
        StubURLProtocol.enqueue(.success((Self.httpResponse(statusCode), data)))
    }

    private let zh = Locale.Language(identifier: "zh")

    // MARK: - 正常路径

    func testTranslatesByIdRegardlessOfReturnOrder() async throws {
        // 故意乱序返回 —— 按 id 对账，不依赖数组顺序
        enqueueCompletion(Self.translationsJSON([(1, "世界"), (0, "你好")]))

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello"), makeSegment(id: 1, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.map(\.id), [0, 1], "结果顺序必须与入参一致")
        XCTAssertEqual(result.map(\.targetText), ["你好", "世界"])
    }

    func testMissingSegmentsFallBackToSourceText() async throws {
        // 模型漏回了 id 1 —— 该片段必须回退原文，而不是丢掉
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello"), makeSegment(id: 1, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first { $0.id == 0 }?.targetText, "你好")
        XCTAssertEqual(result.first { $0.id == 1 }?.targetText, "World")
    }

    func testSendsBearerAuthAndCorrectEndpoint() async throws {
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))

        _ = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        let request = try XCTUnwrap(StubURLProtocol.lastURLRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
    }

    func testParsesJSONWrappedInCodeFences() async throws {
        // 模型有时会把 JSON 包进 ```json 围栏 —— 必须能剥掉
        enqueueCompletion("```json\n" + Self.translationsJSON([(0, "你好")]) + "\n```")

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first?.targetText, "你好")
    }

    // MARK: - 重试

    func testRetriesOnceOn429AndThenSucceeds() async throws {
        enqueueRaw(429)
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first?.targetText, "你好")
        XCTAssertEqual(StubURLProtocol.count, 2, "429 之后应当恰好重试一次")
    }

    func testGivesUpAfterOneRetryOnPersistent429() async {
        enqueueRaw(429)
        enqueueRaw(429)

        do {
            _ = try await makeEngine().translate(
                segments: [makeSegment(id: 0, text: "Hello")],
                sourceLanguage: nil,
                targetLanguage: zh
            )
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(StubURLProtocol.count, 2, "最多两次尝试，不能无限重试")
        }
    }

    func testBadJSONRetriesOnceThenThrows() async {
        enqueueCompletion("这不是 JSON")
        enqueueCompletion("这也不是 JSON")

        do {
            _ = try await makeEngine().translate(
                segments: [makeSegment(id: 0, text: "Hello")],
                sourceLanguage: nil,
                targetLanguage: zh
            )
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(StubURLProtocol.count, 2)
        }
    }

    /// 401/403 是确定性失败（key 不对），重试没有意义 —— 必须立刻抛。
    func testAuthErrorDoesNotRetry() async {
        enqueueRaw(401)

        do {
            _ = try await makeEngine().translate(
                segments: [makeSegment(id: 0, text: "Hello")],
                sourceLanguage: nil,
                targetLanguage: zh
            )
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(StubURLProtocol.count, 1, "鉴权错误不应重试")
        }
    }

    // MARK: - 分块（纯逻辑）

    func testChunkPacksByCharacterLimitWithoutSplittingSegments() {
        let segments = [
            makeSegment(id: 0, text: String(repeating: "a", count: 6)),
            makeSegment(id: 1, text: String(repeating: "b", count: 6)),
            makeSegment(id: 2, text: String(repeating: "c", count: 6))
        ]

        let chunks = LLMTranslationEngine.chunk(segments, limit: 10)

        // 任何一段都不会被拆开；超限即开新块
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.flatMap { $0.map(\.id) }, [0, 1, 2])
    }

    func testChunkKeepsOversizedSegmentAsItsOwnChunk() {
        let oversized = makeSegment(id: 0, text: String(repeating: "a", count: 20))
        let normal = makeSegment(id: 1, text: "hi")

        let chunks = LLMTranslationEngine.chunk([oversized, normal], limit: 10)

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].map(\.id), [0])
        XCTAssertEqual(chunks[1].map(\.id), [1])
    }

    // MARK: - 身份与可用性

    func testAvailabilityRequiresAPIKey() async {
        var configuration = LLMTranslationConfiguration.deepSeekTemplate
        configuration.apiKey = ""
        let engineWithoutKey = LLMTranslationEngine(configuration: configuration)

        let withoutKey = await engineWithoutKey.availability(source: nil, target: zh)
        XCTAssertEqual(withoutKey, .unsupported)

        configuration.apiKey = "k"
        let engineWithKey = LLMTranslationEngine(configuration: configuration)
        let withKey = await engineWithKey.availability(source: nil, target: zh)
        XCTAssertEqual(withKey, .installed)
    }

    func testCacheNamespaceChangesWithHostAndModel() {
        var configuration = LLMTranslationConfiguration.deepSeekTemplate
        configuration.apiKey = "k"
        let deepSeek = LLMTranslationEngine(configuration: configuration)

        configuration.baseURL = URL(string: "https://api.openai.com/v1")!
        configuration.model = "gpt-4o-mini"
        let openAI = LLMTranslationEngine(configuration: configuration)

        XCTAssertEqual(deepSeek.id, "llm.api.deepseek.com.deepseek-flash.v1")
        XCTAssertEqual(openAI.id, "llm.api.openai.com.gpt-4o-mini.v1")
        XCTAssertNotEqual(deepSeek.id, openAI.id, "换服务商/换模型必须隔离缓存")
    }

    // MARK: - endpoint 规整（纯逻辑）

    func testEndpointNormalization() {
        func endpoint(_ base: String) -> String {
            LLMTranslationEngine.endpoint(baseURL: URL(string: base)!).absoluteString
        }

        XCTAssertEqual(endpoint("https://api.deepseek.com"), "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(endpoint("https://api.deepseek.com/"), "https://api.deepseek.com/chat/completions")
        XCTAssertEqual(endpoint("https://api.openai.com/v1"), "https://api.openai.com/v1/chat/completions")
        // 用户直接粘完整 endpoint 时原样使用
        XCTAssertEqual(endpoint("https://x.test/v1/chat/completions"), "https://x.test/v1/chat/completions")
    }

    // MARK: - 通用兼容性与参数协商

    func testOmitsMaxTokensAndMaxCompletionTokensByDefault() async throws {
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))
        enqueueCompletion("成功")

        let engine = makeEngine(baseURL: "https://api.openai.com/v1", model: "gpt-5.4-nano")
        _ = try await engine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )
        _ = try await engine.verifyConnection()

        XCTAssertEqual(StubURLProtocol.requestBodies.count, 2)
        for body in StubURLProtocol.requestBodies {
            XCTAssertNil(body["max_tokens"], "不得发送 max_tokens，避免 GPT-5 / o 系列 400")
            XCTAssertNil(body["max_completion_tokens"])
            XCTAssertNil(body["thinking"], "非 DeepSeek 模型不得发送 thinking")
            XCTAssertEqual(body["reasoning_effort"] as? String, "none", "默认关闭思考时应发送 reasoning_effort=none")
        }
        XCTAssertNotNil(StubURLProtocol.requestBodies[0]["response_format"])
        XCTAssertEqual(StubURLProtocol.requestBodies[0]["stream"] as? Bool, true, "正文翻译应默认启用流式传输以尽早感知超时与卡死")
        XCTAssertNil(StubURLProtocol.requestBodies[1]["response_format"])
        XCTAssertNil(StubURLProtocol.requestBodies[1]["stream"], "连接测试保持非流式简单请求")
    }

    func testThinkingEnabledSendsStandardParametersAndOmitsTemperature() async throws {
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))
        enqueueCompletion(Self.translationsJSON([(0, "世界")]))

        let openAIEngine = makeEngine(
            baseURL: "https://api.openai.com/v1",
            model: "gpt-5.4-mini",
            thinkingEnabled: true
        )
        _ = try await openAIEngine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        let deepSeekEngine = makeEngine(
            baseURL: "https://api.deepseek.com",
            model: "deepseek-flash",
            thinkingEnabled: true
        )
        _ = try await deepSeekEngine.translate(
            segments: [makeSegment(id: 0, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        let openAIBody = StubURLProtocol.requestBodies[0]
        XCTAssertEqual(openAIBody["reasoning_effort"] as? String, "medium")
        XCTAssertNil(openAIBody["thinking"])
        XCTAssertNil(openAIBody["temperature"], "启用思考时默认省略 temperature，避免推理模型 400")

        let deepSeekBody = StubURLProtocol.requestBodies[1]
        XCTAssertEqual((deepSeekBody["thinking"] as? [String: String])?["type"], "enabled")
        XCTAssertNil(deepSeekBody["reasoning_effort"])
        XCTAssertNil(deepSeekBody["temperature"])
    }

    func testStripsRejectedReasoningEffortAndCachesQuirk() async throws {
        enqueueAPIError(
            statusCode: 400,
            message: "Unsupported value: 'reasoning_effort' does not support 'none' with this model.",
            param: "reasoning_effort",
            code: "unsupported_value"
        )
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))
        enqueueCompletion(Self.translationsJSON([(0, "世界")]))

        let engine = makeEngine(baseURL: "https://api.openai.com/v1", model: "gpt-5-mini")
        _ = try await engine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )
        _ = try await engine.translate(
            segments: [makeSegment(id: 0, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(StubURLProtocol.requestBodies.count, 3)
        XCTAssertEqual(StubURLProtocol.requestBodies[0]["reasoning_effort"] as? String, "none")
        XCTAssertNil(StubURLProtocol.requestBodies[1]["reasoning_effort"])
        XCTAssertNil(StubURLProtocol.requestBodies[2]["reasoning_effort"])
    }

    func testStripsRejectedTemperatureAndCachesQuirkAcrossCalls() async throws {
        enqueueAPIError(
            statusCode: 400,
            message: "Unsupported value: 'temperature' does not support 0.3 with this model. Only the default (1) value is supported.",
            param: "temperature",
            code: "unsupported_value"
        )
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))
        enqueueCompletion(Self.translationsJSON([(0, "世界")]))

        let engine = makeEngine(baseURL: "https://api.openai.com/v1", model: "gpt-5-mini")
        let first = try await engine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )
        let second = try await engine.translate(
            segments: [makeSegment(id: 0, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(first.first?.targetText, "你好")
        XCTAssertEqual(second.first?.targetText, "世界")
        XCTAssertEqual(StubURLProtocol.requestBodies.count, 3)
        XCTAssertNotNil(StubURLProtocol.requestBodies[0]["temperature"])
        XCTAssertNil(StubURLProtocol.requestBodies[1]["temperature"])
        XCTAssertNil(StubURLProtocol.requestBodies[2]["temperature"], "已记录的不兼容参数在后续请求中应直接省略")
    }

    func testStripsMultipleRejectedOptionalParameters() async throws {
        enqueueAPIError(
            statusCode: 400,
            message: "Unknown parameter: 'thinking'",
            param: "thinking"
        )
        enqueueAPIError(
            statusCode: 422,
            message: "response_format is not supported for this model"
        )
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))

        let engine = makeEngine(baseURL: "https://proxy.example/v1", model: "deepseek-chat-hosted")
        let result = try await engine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first?.targetText, "你好")
        XCTAssertEqual(StubURLProtocol.requestBodies.count, 3)
        XCTAssertNotNil(StubURLProtocol.requestBodies[0]["thinking"])
        XCTAssertNil(StubURLProtocol.requestBodies[1]["thinking"])
        XCTAssertNotNil(StubURLProtocol.requestBodies[1]["response_format"])
        XCTAssertNil(StubURLProtocol.requestBodies[2]["thinking"])
        XCTAssertNil(StubURLProtocol.requestBodies[2]["response_format"])
    }

    func testUnrelatedBadRequestDoesNotRetryAndSurfacesErrorMessage() async {
        enqueueAPIError(
            statusCode: 400,
            message: "The model `missing-model` does not exist",
            param: "model",
            code: "model_not_found"
        )

        let engine = makeEngine(baseURL: "https://api.openai.com/v1", model: "missing-model")
        do {
            _ = try await engine.translate(
                segments: [makeSegment(id: 0, text: "Hello")],
                sourceLanguage: nil,
                targetLanguage: zh
            )
            XCTFail("应当抛错")
        } catch {
            XCTAssertEqual(StubURLProtocol.count, 1)
            XCTAssertTrue(String(describing: error).contains("missing-model"))
        }
    }

    // MARK: - 流式传输、超时重试与异常退化保护

    func testTranslatesFromSSEStreamResponse() async throws {
        enqueueSSE(deltas: [
            #"{"trans"#,
            #"lations":[{"id":1,"text":"世界"},"#,
            #"{"id":0,"text":"你好"}]}"#
        ])

        let result = try await makeEngine(baseURL: "https://api.openai.com/v1", model: "gpt-5.4-nano").translate(
            segments: [makeSegment(id: 0, text: "Hello"), makeSegment(id: 1, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.map(\.id), [0, 1])
        XCTAssertEqual(result.map(\.targetText), ["你好", "世界"])
        XCTAssertEqual(StubURLProtocol.requestBodies.first?["stream"] as? Bool, true)
    }

    func testStripsRejectedStreamParameterAndCachesQuirk() async throws {
        enqueueAPIError(
            statusCode: 400,
            message: "Unsupported parameter: 'stream' is not supported for this deployment",
            param: "stream"
        )
        enqueueCompletion(Self.translationsJSON([(0, "你好")]))
        enqueueCompletion(Self.translationsJSON([(0, "世界")]))

        let engine = makeEngine(baseURL: "https://proxy.example/v1", model: "no-stream-model")
        let first = try await engine.translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )
        let second = try await engine.translate(
            segments: [makeSegment(id: 0, text: "World")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(first.first?.targetText, "你好")
        XCTAssertEqual(second.first?.targetText, "世界")
        XCTAssertEqual(StubURLProtocol.requestBodies.count, 3)
        XCTAssertEqual(StubURLProtocol.requestBodies[0]["stream"] as? Bool, true)
        XCTAssertNil(StubURLProtocol.requestBodies[1]["stream"])
        XCTAssertNil(StubURLProtocol.requestBodies[2]["stream"])
    }

    func testTimedOutRequestRetriesOnceAndSucceeds() async throws {
        StubURLProtocol.enqueue(.failure(URLError(.timedOut)))
        enqueueSSE(deltas: [Self.translationsJSON([(0, "你好")])])

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first?.targetText, "你好")
        XCTAssertEqual(StubURLProtocol.count, 2)
    }

    func testRunawayStreamRepetitionAbortsAndRetries() async throws {
        // 模拟小模型陷入不可见字符/空白无限复读（超过单块输出上限）
        let runawayChunks = Array(repeating: String(repeating: "\u{2007}\u{034F} ", count: 2_000), count: 8)
        enqueueSSE(deltas: runawayChunks)
        enqueueSSE(deltas: [Self.translationsJSON([(0, "你好")])])

        let result = try await makeEngine().translate(
            segments: [makeSegment(id: 0, text: "Hello")],
            sourceLanguage: nil,
            targetLanguage: zh
        )

        XCTAssertEqual(result.first?.targetText, "你好")
        XCTAssertEqual(StubURLProtocol.count, 2, "异常冗长的复读流应立即中止并重试一次")
    }

    func testCancelledTransportErrorDoesNotRetry() async {
        StubURLProtocol.enqueue(.failure(URLError(.cancelled)))

        do {
            _ = try await makeEngine().translate(
                segments: [makeSegment(id: 0, text: "Hello")],
                sourceLanguage: nil,
                targetLanguage: zh
            )
            XCTFail("取消应当立即抛出 CancellationError")
        } catch is CancellationError {
            XCTAssertEqual(StubURLProtocol.count, 1, "主动取消绝不应重试")
        } catch {
            XCTFail("期望 CancellationError，实际收到：\(error)")
        }
    }
}
