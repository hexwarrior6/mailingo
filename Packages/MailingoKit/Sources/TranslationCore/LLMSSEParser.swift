import EmailCore
import Foundation

/// OpenAI 兼容 SSE 流式响应收集、增量解析与失控复读保护。
extension LLMTranslationEngine {

    func collectData(_ asyncBytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in asyncBytes {
            try Task.checkCancellation()
            data.append(byte)
        }
        return data
    }

    func collectSSEStream(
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
}
