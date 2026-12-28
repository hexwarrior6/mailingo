import EmailCore
import Foundation
import os

/// LLM 引擎的连接配置。字段都会进设置界面，由用户填写；
/// API Key 在钥匙串里，这里只携带明文（引擎请求时用）。
public struct LLMTranslationConfiguration: Sendable {
    /// OpenAI 兼容的 base 地址（如 `https://api.deepseek.com`）；
    /// 也可以直接填完整 endpoint（含 `chat/completions`），按原样使用。
    public var baseURL: URL
    public var apiKey: String
    public var model: String
    /// 单次请求的空闲/等待超时（秒）。流式模式下这是首字节和块间空闲超时，
    /// 正常生成不会被长文本打断，一旦上游静默卡死可在几十秒内自动重试。
    public var timeout: TimeInterval
    /// 是否启用模型思考（推理）。翻译场景默认关闭以降低延迟与 token 消耗；
    /// 服务商/模型不支持对应参数时，引擎会自动剥离并回退默认行为。
    public var thinkingEnabled: Bool

    public init(
        baseURL: URL,
        apiKey: String,
        model: String,
        timeout: TimeInterval = 45,
        thinkingEnabled: Bool = false
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.timeout = timeout
        self.thinkingEnabled = thinkingEnabled
    }

    /// DeepSeek 官方模板（2026-09 按 api-docs.deepseek.com 核对：
    /// deepseek-flash = V4.1-Flash，1M 上下文，支持 JSON 输出）。
    public static let deepSeekTemplate = LLMTranslationConfiguration(
        baseURL: URL(string: "https://api.deepseek.com")!,
        apiKey: "",
        model: "deepseek-flash"
    )
}

/// 通用 OpenAI 兼容的大模型翻译引擎（DeepSeek / 智谱 / Moonshot / OpenAI /
/// SiliconFlow……凡是 chat/completions 兼容接口都能接）。
///
/// PRODUCT.md §13 的模块草图早就画了它；协议侧 `hasFullContext = true`
/// 的语义正是为它定义的 —— 管线**不剔除孤立虚词**，全部片段按文档顺序
/// 拼成带编号的完整原文交给模型，让它在整封邮件的语境里翻，
/// ` to `、`th` 这类被行内标签切开的虚词也能翻对。
///
/// 与 Apple 引擎的两点结构差异：
/// - 不需要 `AppleTranslationSessionBroker`（那是 SwiftUI `.translationTask`
///   的桥，HTTP 请求直接 `URLSession` 就行）；
/// - 缓存命名空间 `id` 带上 host 与模型名 —— 换模型 = 换缓存，互不污染。
public struct LLMTranslationEngine: TranslationEngine {

    // MARK: - 引擎身份

    /// 进缓存 key：host + 模型名进入命名空间，换服务商/换模型即自动隔离。
    public var id: String {
        let host = configuration.baseURL.host ?? "unknown"
        return "llm.\(host).\(configuration.model).v1"
    }

    public var displayName: String { "大模型（\(configuration.model)）" }

    public let hasFullContext = true

    // MARK: - 构造

    private static let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "llm")

    /// 复用的共享 ephemeral 会话：避免每次计算 `effectiveEngine` 都新建并泄漏 URLSession，
    /// 同时允许同主机的 HTTP/2 连接复用；单次超时由每个 `URLRequest.timeoutInterval` 独立控制。
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    public let configuration: LLMTranslationConfiguration
    /// 测试注入点：真机复用 `sharedSession`（不共享 Cookie/磁盘缓存）。
    private let session: URLSession
    /// 429 / 5xx / 坏 JSON 的重试间隔。测试里传 0.01 避免真睡。
    private let retryDelay: TimeInterval

    public init(configuration: LLMTranslationConfiguration, session: URLSession? = nil, retryDelay: TimeInterval = 1.5) {
        self.configuration = configuration
        self.retryDelay = retryDelay
        self.session = session ?? Self.sharedSession
    }

    public func availability(source: Locale.Language?, target: Locale.Language) async -> TranslationAvailability {
        // LLM 引擎没有"语言对"概念，只看有没有配置 key。
        configuration.apiKey.isEmpty ? .unsupported : .installed
    }

    // MARK: - 翻译

    /// 单块的目标字符量。太大单请求慢且失败重试代价高，太小请求次数多；
    /// 典型邮件一两个块就能装下，长邮件自然切分并逐块上报进度。
    static let chunkCharacterLimit = 6_000

    public func translate(
        segments: [TranslationSegment],
        sourceLanguage: Locale.Language?,
        targetLanguage: Locale.Language,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> [TranslatedSegment] {
        guard !segments.isEmpty else { return [] }
        guard !configuration.apiKey.isEmpty else {
            throw TranslationEngineError.engineFailed("大模型翻译还没有配置 API Key —— 到 设置 → 翻译（大模型）里填写。")
        }

        let chunks = Self.chunk(segments, limit: Self.chunkCharacterLimit)
        let totalChars = segments.reduce(0) { $0 + $1.sourceText.count }
        let host = configuration.baseURL.host ?? "unknown"
        let started = Date()
        Self.trace.notice(
            "translate start model=\(configuration.model, privacy: .public) host=\(host, privacy: .public) segments=\(segments.count) chunks=\(chunks.count) chars=\(totalChars) thinking=\(configuration.thinkingEnabled)"
        )

        var collected: [Int: String] = [:]
        var completed = 0

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let translations = try await translateChunk(
                chunk,
                chunkIndex: index + 1,
                chunkCount: chunks.count,
                source: sourceLanguage,
                target: targetLanguage
            )
            for (id, text) in translations where collected[id] == nil {
                collected[id] = text
            }
            completed += chunk.count
            progress(completed, segments.count)
        }

        let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
        Self.trace.notice(
            "translate done model=\(configuration.model, privacy: .public) matched=\(collected.count)/\(segments.count) elapsed=\(elapsedMs)ms"
        )

        // 与 Apple 引擎同一约定：按 id 装配，缺失的回退原文，顺序与入参一致。
        return segments.map { segment in
            TranslatedSegment(id: segment.id, targetText: collected[segment.id] ?? segment.sourceText)
        }
    }

    // MARK: - 连接测试

    /// 设置里「测试连接」用：一条最小请求，返回模型回复的原文。
    public func verifyConnection() async throws -> String {
        let messages = [ChatMessage(role: "user", content: "请只回复两个字：成功")]
        let response = try await withRetry {
            try await sendWithCompatibilityFallback(
                messages: messages,
                expectsJSONObject: false,
                expectsStream: false,
                maxContentCharacters: 4_000
            )
        }
        guard let content = response.choices?.first?.message?.content,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranslationEngineError.engineFailed(
                "模型返回了空内容（finish_reason=\(response.choices?.first?.finish_reason ?? "unknown")）"
            )
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 分块（纯逻辑，便于单测）

    /// 按字符量把片段装箱。单个超长片段（SegmentExtractor 上限 4000 字符）
    /// 自成一块；块与块之间不跨越片段边界。
    static func chunk(_ segments: [TranslationSegment], limit: Int) -> [[TranslationSegment]] {
        var chunks: [[TranslationSegment]] = []
        var current: [TranslationSegment] = []
        var currentCount = 0

        for segment in segments {
            let count = segment.sourceText.count
            if !current.isEmpty, currentCount + count > limit {
                chunks.append(current)
                current = []
                currentCount = 0
            }
            current.append(segment)
            currentCount += count
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: - 单块翻译

    private func translateChunk(
        _ chunk: [TranslationSegment],
        chunkIndex: Int,
        chunkCount: Int,
        source: Locale.Language?,
        target: Locale.Language
    ) async throws -> [(Int, String)] {
        let chunkChars = chunk.reduce(0) { $0 + $1.sourceText.count }
        // 防止小模型陷入无限复读（例如重复空白/填充符）占满整条输出预算：
        // 正常 JSON 译文长度远低于原文 6 倍 + 8KB。
        let maxContentChars = max(24_000, chunkChars * 6 + 8_000)
        let messages = [
            ChatMessage(role: "system", content: Self.systemPrompt),
            ChatMessage(role: "user", content: try Self.userPayload(chunk: chunk, source: source, target: target))
        ]
        // 「请求 + 解析」整体进重试：429/5xx/传输失败/超时/模型偶发输出残缺 JSON，
        // 重试一次常常就好了；仍失败才把真实原因抛给调用方。
        return try await withRetry {
            let started = Date()
            let response = try await sendWithCompatibilityFallback(
                messages: messages,
                expectsJSONObject: true,
                expectsStream: true,
                maxContentCharacters: maxContentChars
            )
            let content = response.choices?.first?.message?.content ?? ""
            let finishReason = response.choices?.first?.finish_reason ?? "unknown"
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // 空正文多半是输出被截断（finish_reason=length）——带上原因便于定位
                throw Retryable(underlying: TranslationEngineError.engineFailed(
                    "模型返回了空内容（finish_reason=\(finishReason)）"
                ))
            }
            switch Self.parseTranslations(from: content) {
            case .success(let translations):
                let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                Self.trace.notice(
                    "chunk \(chunkIndex)/\(chunkCount) ok segs=\(chunk.count) inChars=\(chunkChars) outChars=\(content.count) finish=\(finishReason, privacy: .public) elapsed=\(elapsedMs)ms"
                )
                return translations
            case .failure(let error):
                throw Retryable(underlying: error)
            }
        }
    }

    static let systemPrompt = """
    你是专业的邮件翻译引擎。用户会给出一份 JSON：目标语言、以及带编号的邮件文本片段（按阅读顺序）。
    把每个片段翻译成目标语言。要求：
    - 译文自然、忠实，保持原文的语气与礼貌等级；
    - URL、电子邮箱地址、代码与命令、文件名、纯数字保持原样，不要翻译；
    - 严格按片段边界翻译，不要合并或拆分片段；
    - 片段可能被行内链接切开，语义上前后相连，请结合整份上下文理解；
    - 只输出 JSON 对象 {"translations":[{"id":编号,"text":"译文"}]}，不要输出任何其他文字。
    """

    private static func userPayload(chunk: [TranslationSegment], source: Locale.Language?, target: Locale.Language) throws -> String {
        let payload: [String: Any] = [
            "source_language": source.map { TranslationLanguages.displayName(for: $0) } ?? "自动检测",
            "target_language": TranslationLanguages.displayName(for: target),
            "segments": chunk.map { ["id": $0.id, "text": $0.sourceText] }
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    /// 模型输出解析：剥掉可能的 ```json 围栏/前后闲话，取首尾大括号之间解码。
    /// 解析失败抛可重试错误 —— 模型偶发输出残缺，重试一次常常就好了。
    static func parseTranslations(from content: String) -> Result<[(Int, String)], TranslationEngineError> {
        var cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start < end {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8),
              let payload = try? JSONDecoder().decode(TranslationPayload.self, from: data) else {
            return .failure(.engineFailed("模型返回的内容不是有效的翻译 JSON"))
        }
        return .success(payload.translations.map { ($0.id, $0.text) })
    }

    private struct TranslationPayload: Decodable {
        struct Item: Decodable {
            let id: Int
            let text: String
        }
        let translations: [Item]
    }

    // MARK: - HTTP

    private struct ChatMessage: Encodable {
        let role: String
        let content: String
    }

    private struct Thinking: Encodable {
        let type: String
    }

    private struct ResponseFormat: Encodable {
        let type: String
    }

    /// 故意不发 `max_tokens` / `max_completion_tokens`：
    /// - OpenAI GPT-5 / o 系列会直接 400 拒绝 `max_tokens`（要求 `max_completion_tokens`），
    ///   而 DeepSeek 等兼容接口仍使用 `max_tokens`；
    /// - 省略后所有主流 OpenAI 兼容服务商都按模型默认上限输出，也避免思考 token 挤占
    ///   `verifyConnection` 之类的小预算导致空正文，并规避部分模型在
    ///   `reasoning_effort: "none"` + `max_completion_tokens` 组合下的兼容问题。
    private struct ChatCompletionRequest: Encodable {
        let model: String
        let messages: [ChatMessage]
        let temperature: Double?
        let response_format: ResponseFormat?
        let thinking: Thinking?
        let reasoning_effort: String?
        let stream: Bool?
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let error: APIErrorEnvelope.Detail?
    }

    struct APIErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let message: String?
            let param: String?
            let code: String?
            let type: String?
        }
        let error: Detail?
    }

    struct ChatCompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let error: APIErrorEnvelope.Detail?
    }

    /// 可降级的可选参数：某些模型/兼容端点会用 HTTP 400/422 拒绝这些字段，
    /// 命中后自动剥离并按 endpoint+model 记住，避免后续分块重复试错。
    enum OptionalParameter: String, CaseIterable, Sendable {
        case temperature
        case responseFormat = "response_format"
        case thinking
        case reasoningEffort = "reasoning_effort"
        case stream
    }

    struct RequestOptions: Equatable, Sendable {
        var includeTemperature: Bool
        var includeResponseFormat: Bool
        var includeThinking: Bool
        var includeReasoningEffort: Bool
        var includeStream: Bool

        mutating func disable(_ parameter: OptionalParameter) {
            switch parameter {
            case .temperature: includeTemperature = false
            case .responseFormat: includeResponseFormat = false
            case .thinking: includeThinking = false
            case .reasoningEffort: includeReasoningEffort = false
            case .stream: includeStream = false
            }
        }

        func includes(_ parameter: OptionalParameter) -> Bool {
            switch parameter {
            case .temperature: return includeTemperature
            case .responseFormat: return includeResponseFormat
            case .thinking: return includeThinking
            case .reasoningEffort: return includeReasoningEffort
            case .stream: return includeStream
            }
        }
    }

    /// 会话内的可选参数兼容性缓存（按 endpoint + model 隔离）。
    private final class CompatibilityStore: @unchecked Sendable {
        private let lock = NSLock()
        private var unsupported: [String: Set<OptionalParameter>] = [:]

        func unsupportedParameters(for key: String) -> Set<OptionalParameter> {
            lock.lock(); defer { lock.unlock() }
            return unsupported[key] ?? []
        }

        func markUnsupported(_ parameter: OptionalParameter, for key: String) {
            lock.lock(); defer { lock.unlock() }
            unsupported[key, default: []].insert(parameter)
        }

        func reset() {
            lock.lock(); defer { lock.unlock() }
            unsupported.removeAll()
        }
    }

    private static let compatibilityStore = CompatibilityStore()

    static func resetCompatibilityCache() {
        compatibilityStore.reset()
    }

    private var compatibilityKey: String {
        "\(Self.endpoint(baseURL: configuration.baseURL).absoluteString)|\(configuration.model.lowercased())"
    }

    /// DeepSeek V4.1 系列使用 `thinking: { type: "enabled" | "disabled" }` 开关思考；
    /// 其余 OpenAI 兼容模型走标准的 `reasoning_effort: "medium" | "none"`。
    /// 若托管方或模型不支持对应字段，兼容降级逻辑会在收到 400/422 后自动剥离并重试。
    static func usesThinkingObject(forModel model: String) -> Bool {
        model.lowercased().contains("deepseek")
    }

    private func defaultRequestOptions(expectsJSONObject: Bool, expectsStream: Bool) -> RequestOptions {
        let skipped = Self.compatibilityStore.unsupportedParameters(for: compatibilityKey)
        let usesThinking = Self.usesThinkingObject(forModel: configuration.model)
        return RequestOptions(
            // 启用推理时多数模型不接受自定义 temperature，直接省略避免多余 400。
            includeTemperature: !configuration.thinkingEnabled && !skipped.contains(.temperature),
            includeResponseFormat: expectsJSONObject && !skipped.contains(.responseFormat),
            includeThinking: usesThinking && !skipped.contains(.thinking),
            includeReasoningEffort: !usesThinking && !skipped.contains(.reasoningEffort),
            includeStream: expectsStream && !skipped.contains(.stream)
        )
    }

    private func chatRequest(
        messages: [ChatMessage],
        options: RequestOptions
    ) throws -> URLRequest {
        var request = URLRequest(url: Self.endpoint(baseURL: configuration.baseURL))
        request.httpMethod = "POST"
        request.timeoutInterval = configuration.timeout
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            ChatCompletionRequest(
                model: configuration.model,
                messages: messages,
                temperature: options.includeTemperature ? 0.3 : nil,
                response_format: options.includeResponseFormat ? ResponseFormat(type: "json_object") : nil,
                thinking: options.includeThinking ? Thinking(type: configuration.thinkingEnabled ? "enabled" : "disabled") : nil,
                reasoning_effort: options.includeReasoningEffort ? (configuration.thinkingEnabled ? "medium" : "none") : nil,
                stream: options.includeStream ? true : nil
            )
        )
        return request
    }

    /// base 地址 + `/chat/completions`。用户直接粘完整 endpoint 时按原样使用；
    /// 兼容带不带 `/v1` 与尾斜杠的写法。
    static func endpoint(baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        let path = components.path
        if path.contains("chat/completions") { return baseURL }
        if path.hasSuffix("/") {
            components.path = path + "chat/completions"
        } else {
            components.path = path + "/chat/completions"
        }
        return components.url ?? baseURL
    }

    /// 可重试错误包装：429 / 5xx / 传输失败 / 200 但 JSON 无效。
    private struct Retryable: Error { let underlying: Error }

    /// 内部控制流：HTTP 400/422 明确拒绝某个可选参数时立即剥离重试。
    private struct UnsupportedParameterError: Error {
        let parameter: OptionalParameter
    }

    /// 统一重试骨架：可重试错误退避后**最多再试一次**（共 2 次尝试），
    /// 其余错误原样抛出。取消在睡眠后立即响应。
    private func withRetry<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await operation()
            } catch let retryable as Retryable {
                if attempt >= 2 {
                    Self.trace.error("LLM request failed after \(attempt) attempts: \(String(describing: retryable.underlying), privacy: .public)")
                    throw retryable.underlying
                }
                Self.trace.notice("LLM request retryable error on attempt \(attempt), retrying: \(String(describing: retryable.underlying), privacy: .public)")
                try? await Task.sleep(for: .seconds(retryDelay))
                try Task.checkCancellation()
            }
        }
    }

    /// 发送请求；若服务商因可选参数不兼容返回 400/422，按参数逐项剥离并缓存后立即重发。
    private func sendWithCompatibilityFallback(
        messages: [ChatMessage],
        expectsJSONObject: Bool,
        expectsStream: Bool,
        maxContentCharacters: Int
    ) async throws -> ChatCompletionResponse {
        var options = defaultRequestOptions(expectsJSONObject: expectsJSONObject, expectsStream: expectsStream)
        let key = compatibilityKey

        while true {
            let request = try chatRequest(messages: messages, options: options)
            do {
                return try await sendOnce(request, options: options, maxContentCharacters: maxContentCharacters)
            } catch let error as UnsupportedParameterError {
                guard options.includes(error.parameter) else {
                    throw TranslationEngineError.engineFailed("服务商拒绝了参数 \(error.parameter.rawValue)")
                }
                Self.trace.notice("compatibility strip param=\(error.parameter.rawValue, privacy: .public) model=\(configuration.model, privacy: .public)")
                options.disable(error.parameter)
                Self.compatibilityStore.markUnsupported(error.parameter, for: key)
                try Task.checkCancellation()
            }
        }
    }

    private func sendOnce(
        _ request: URLRequest,
        options: RequestOptions,
        maxContentCharacters: Int
    ) async throws -> ChatCompletionResponse {
        let started = Date()
        let asyncBytes: URLSession.AsyncBytes
        let httpResponse: HTTPURLResponse
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw TranslationEngineError.engineFailed("服务商返回了非 HTTP 响应")
            }
            asyncBytes = bytes
            httpResponse = http
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TranslationEngineError {
            throw error
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                throw CancellationError()
            }
            // 传输层失败（超时、断网）—— 可重试
            throw Retryable(underlying: TranslationEngineError.engineFailed("网络请求失败：\(error.localizedDescription)"))
        }

        let ttfbMs = Int(Date().timeIntervalSince(started) * 1000)
        let contentType = (httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

        if (200..<300).contains(httpResponse.statusCode), contentType.contains("text/event-stream") {
            let streamed = try await collectSSEStream(
                asyncBytes,
                maxContentCharacters: maxContentCharacters
            )
            let totalMs = Int(Date().timeIntervalSince(started) * 1000)
            Self.trace.notice(
                "SSE complete status=\(httpResponse.statusCode) ttfb=\(ttfbMs)ms total=\(totalMs)ms chars=\(streamed.choices?.first?.message?.content?.count ?? 0) finish=\(streamed.choices?.first?.finish_reason ?? "unknown", privacy: .public)"
            )
            return streamed
        }

        let data: Data
        do {
            data = try await collectData(asyncBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                throw CancellationError()
            }
            throw Retryable(underlying: TranslationEngineError.engineFailed("网络请求失败：\(error.localizedDescription)"))
        }

        switch httpResponse.statusCode {
        case 200..<300:
            do {
                let decoded = try decode(data)
                Self.trace.notice(
                    "HTTP complete status=\(httpResponse.statusCode) ttfb=\(ttfbMs)ms bytes=\(data.count)"
                )
                return decoded
            } catch let error as TranslationEngineError {
                throw error
            } catch {
                // 200 但内容不可解析 —— 模型偶发输出残缺，值得重试一次
                throw Retryable(underlying: TranslationEngineError.engineFailed("模型返回内容无法解析：\(Self.prefix(data))"))
            }
        case 400, 422:
            if let rejected = Self.rejectedOptionalParameter(in: data, options: options) {
                throw UnsupportedParameterError(parameter: rejected)
            }
            throw TranslationEngineError.engineFailed(
                "HTTP \(httpResponse.statusCode)：\(Self.apiErrorMessage(data) ?? Self.prefix(data))"
            )
        case 429, 500...599:
            throw Retryable(underlying: TranslationEngineError.engineFailed(
                "服务商暂时不可用（HTTP \(httpResponse.statusCode)）：\(Self.apiErrorMessage(data) ?? Self.prefix(data))"
            ))
        case 401, 403:
            throw TranslationEngineError.engineFailed("API Key 无效或没有权限（HTTP \(httpResponse.statusCode)）：\(Self.apiErrorMessage(data) ?? Self.prefix(data))")
        default:
            throw TranslationEngineError.engineFailed("HTTP \(httpResponse.statusCode)：\(Self.apiErrorMessage(data) ?? Self.prefix(data))")
        }
    }

    private func collectData(_ asyncBytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            data.append(byte)
        }
        return data
    }

    private func collectSSEStream(
        _ asyncBytes: URLSession.AsyncBytes,
        maxContentCharacters: Int
    ) async throws -> ChatCompletionResponse {
        var content = ""
        var finishReason: String?
        var lineBuffer = Data()
        let decoder = JSONDecoder()

        do {
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                if byte == 0x0A { // '\n'
                    if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
                    let line = String(decoding: lineBuffer, as: UTF8.self)
                    lineBuffer.removeAll(keepingCapacity: true)
                    if try consumeSSELine(
                        line,
                        decoder: decoder,
                        content: &content,
                        finishReason: &finishReason,
                        maxContentCharacters: maxContentCharacters
                    ) {
                        break
                    }
                } else {
                    lineBuffer.append(byte)
                }
            }
            if !lineBuffer.isEmpty {
                if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
                let line = String(decoding: lineBuffer, as: UTF8.self)
                _ = try consumeSSELine(
                    line,
                    decoder: decoder,
                    content: &content,
                    finishReason: &finishReason,
                    maxContentCharacters: maxContentCharacters
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let retryable as Retryable {
            throw retryable
        } catch let error as TranslationEngineError {
            throw error
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                throw CancellationError()
            }
            throw Retryable(underlying: TranslationEngineError.engineFailed("流式响应中断：\(error.localizedDescription)"))
        }

        return ChatCompletionResponse(
            choices: [
                .init(
                    message: .init(content: content),
                    finish_reason: finishReason
                )
            ],
            error: nil
        )
    }

    /// 处理单行 SSE 数据；返回 `true` 表示收到 `[DONE]`。
    private func consumeSSELine(
        _ rawLine: String,
        decoder: JSONDecoder,
        content: inout String,
        finishReason: inout String?,
        maxContentCharacters: Int
    ) throws -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(":") else { return false }
        guard trimmed.hasPrefix("data:") else { return false }

        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return true }
        guard !payload.isEmpty, let data = payload.data(using: .utf8) else { return false }

        let chunk: StreamChunk
        do {
            chunk = try decoder.decode(StreamChunk.self, from: data)
        } catch {
            // 部分兼容代理会夹杂非标准心跳事件，忽略非 JSON / 无关帧；若整段最终无正文会触发外层重试
            return false
        }
        if let apiError = chunk.error {
            throw TranslationEngineError.engineFailed(apiError.message ?? "服务商返回了错误")
        }
        if let choice = chunk.choices?.first {
            if let piece = choice.delta?.content, !piece.isEmpty {
                content.append(piece)
                if content.count > maxContentCharacters {
                    throw Retryable(underlying: TranslationEngineError.engineFailed(
                        "模型输出异常冗长（超过 \(maxContentCharacters) 字符），已中止并重试"
                    ))
                }
            }
            if let reason = choice.finish_reason, !reason.isEmpty {
                finishReason = reason
            }
        }
        return false
    }

    static func rejectedOptionalParameter(in data: Data, options: RequestOptions) -> OptionalParameter? {
        guard let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
              let detail = envelope.error else {
            return nil
        }

        if let param = detail.param?.lowercased() {
            for candidate in OptionalParameter.allCases where options.includes(candidate) {
                if param == candidate.rawValue || param.hasPrefix("\(candidate.rawValue).") {
                    return candidate
                }
            }
        }

        guard let message = detail.message?.lowercased() else { return nil }
        let rejectionMarkers = [
            "unsupported",
            "not supported",
            "does not support",
            "only the default",
            "unknown parameter",
            "unrecognized",
            "not permitted",
            "unexpected keyword",
            "extra inputs",
            "invalid parameter"
        ]
        guard rejectionMarkers.contains(where: { message.contains($0) }) else { return nil }

        for candidate in OptionalParameter.allCases where options.includes(candidate) {
            if message.contains(candidate.rawValue) {
                return candidate
            }
        }
        return nil
    }

    private func decode(_ data: Data) throws -> ChatCompletionResponse {
        let response = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        if let apiError = response.error {
            throw TranslationEngineError.engineFailed(apiError.message ?? "服务商返回了错误")
        }
        return response
    }

    private static func apiErrorMessage(_ data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
              let message = envelope.error?.message else { return nil }
        return message
    }

    private static func prefix(_ data: Data) -> String {
        String(decoding: data.prefix(300), as: UTF8.self)
    }
}
