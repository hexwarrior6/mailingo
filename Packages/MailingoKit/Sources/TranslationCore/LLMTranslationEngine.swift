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
/// 协议 DTO、参数兼容降级与 SSE 流式解析分别位于 `LLMProtocol.swift` 与 `LLMSSEParser.swift`。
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

    static let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "llm")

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
    let session: URLSession
    /// 429 / 5xx / 坏 JSON 的重试间隔。测试里传 0.01 避免真睡。
    let retryDelay: TimeInterval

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

    // MARK: - 重试与发送编排

    /// 统一重试骨架：可重试错误退避后**最多再试一次**（共 2 次尝试），
    /// 其余错误原样抛出。取消在睡眠后立即响应。
    func withRetry<T>(_ operation: () async throws -> T) async throws -> T {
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
    func sendWithCompatibilityFallback(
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
}
