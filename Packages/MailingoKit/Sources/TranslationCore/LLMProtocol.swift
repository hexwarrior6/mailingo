import EmailCore
import Foundation
import Synchronization

/// OpenAI 兼容协议 DTO、可选参数兼容性缓存与 HTTP 请求构造。
extension LLMTranslationEngine {

    struct TranslationPayload: Decodable {
        struct Item: Decodable {
            let id: Int
            let text: String
        }
        let translations: [Item]
    }

    struct ChatMessage: Encodable {
        let role: String
        let content: String
    }

    struct Thinking: Encodable {
        let type: String
    }

    struct ResponseFormat: Encodable {
        let type: String
    }

    /// 故意不发 `max_tokens` / `max_completion_tokens`：
    /// - OpenAI GPT-5 / o 系列会直接 400 拒绝 `max_tokens`（要求 `max_completion_tokens`），
    ///   而 DeepSeek 等兼容接口仍使用 `max_tokens`；
    /// - 省略后所有主流 OpenAI 兼容服务商都按模型默认上限输出，也避免思考 token 挤占
    ///   `verifyConnection` 之类的小预算导致空正文，并规避部分模型在
    ///   `reasoning_effort: "none"` + `max_completion_tokens` 组合下的兼容问题。
    struct ChatCompletionRequest: Encodable {
        let model: String
        let messages: [ChatMessage]
        let temperature: Double?
        let response_format: ResponseFormat?
        let thinking: Thinking?
        let reasoning_effort: String?
        let stream: Bool?
    }

    struct StreamChunk: Decodable {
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

    /// 可重试错误包装：429 / 5xx / 传输失败 / 200 但 JSON 无效。
    struct Retryable: Error { let underlying: Error }

    /// 内部控制流：HTTP 400/422 明确拒绝某个可选参数时立即剥离重试。
    struct UnsupportedParameterError: Error {
        let parameter: OptionalParameter
    }

    /// 会话内的可选参数兼容性缓存（按 endpoint + model 隔离，基于 macOS 15 `Mutex` 无锁逃逸）。
    final class CompatibilityStore: Sendable {
        private let unsupported = Mutex<[String: Set<OptionalParameter>]>([:])

        func unsupportedParameters(for key: String) -> Set<OptionalParameter> {
            unsupported.withLock { $0[key] ?? [] }
        }

        func markUnsupported(_ parameter: OptionalParameter, for key: String) {
            unsupported.withLock { _ = $0[key, default: []].insert(parameter) }
        }

        func reset() {
            unsupported.withLock { $0.removeAll() }
        }
    }

    static let compatibilityStore = CompatibilityStore()

    static func resetCompatibilityCache() {
        compatibilityStore.reset()
    }

    var compatibilityKey: String {
        "\(Self.endpoint(baseURL: configuration.baseURL).absoluteString)|\(configuration.model.lowercased())"
    }

    /// DeepSeek V4.1 系列使用 `thinking: { type: "enabled" | "disabled" }` 开关思考；
    /// 其余 OpenAI 兼容模型走标准的 `reasoning_effort: "medium" | "none"`。
    /// 若托管方或模型不支持对应字段，兼容降级逻辑会在收到 400/422 后自动剥离并重试。
    static func usesThinkingObject(forModel model: String) -> Bool {
        model.lowercased().contains("deepseek")
    }

    func defaultRequestOptions(expectsJSONObject: Bool, expectsStream: Bool) -> RequestOptions {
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

    func chatRequest(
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

    func decode(_ data: Data) throws -> ChatCompletionResponse {
        let response = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        if let apiError = response.error {
            throw TranslationEngineError.engineFailed(apiError.message ?? "服务商返回了错误")
        }
        return response
    }

    static func apiErrorMessage(_ data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: data),
              let message = envelope.error?.message else { return nil }
        return message
    }

    static func prefix(_ data: Data) -> String {
        String(decoding: data.prefix(300), as: UTF8.self)
    }
}
