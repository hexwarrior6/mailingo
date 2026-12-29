import Cache
import EmailCore
import Foundation
import os
import TranslationCore

/// 管理当前邮件内所有图片的翻译状态、缓存恢复、点击切换与自动翻译排队。
///
/// 与正文翻译解耦，避免 `InspectorModel` 同时承载正文字段与图片翻译细节。
@MainActor
final class ImageTranslationCoordinator {

    /// 单张图片的翻译状态。键是图源键（内联 = Content-ID，外部 = URL）；**不在字典里 = 未翻译（idle）**。
    enum State: Sendable, Equatable {
        case running
        case translated
        case failed(String)
    }

    private(set) var states: [String: State] = [:]
    private(set) var results: [String: TranslatedImage] = [:]

    private let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "follow")

    var onStateChange: (() -> Void)?
    var onFailure: ((String) -> Void)?

    /// 切换邮件时整体清空图片状态（原位角标回到未翻译）。
    func reset() {
        guard !states.isEmpty || !results.isEmpty else { return }
        states = [:]
        results = [:]
        onStateChange?()
    }

    /// 浮标点击入口：没翻过的开始翻；已翻译的切回原图。
    func handleAction(
        for key: String,
        analysis: EmailAnalysis?,
        targetLanguage: Locale.Language,
        expectedToken: UUID,
        currentRunToken: @escaping () -> UUID
    ) {
        if states[key] == .translated {
            // 切回原图：撤掉图源覆盖与状态即可（缓存还在，再点不花钱）
            states[key] = nil
            results[key] = nil
            onStateChange?()
            return
        }
        Task { [weak self] in
            await self?.translateImage(
                key: key,
                analysis: analysis,
                targetLanguage: targetLanguage,
                expectedToken: expectedToken,
                currentRunToken: currentRunToken
            )
        }
    }

    /// 「图片自动翻译」打开时：正文落定后把当前邮件所有可翻的图排个队。
    /// 内联图始终参与；**外部图只在远程内容被放行时参与**。腾讯接口限频 1 次/秒。
    func maybeAutoTranslate(
        analysis: EmailAnalysis?,
        splicedHTML: String?,
        targetLanguage: Locale.Language,
        expectedToken: UUID,
        currentRunToken: @escaping () -> UUID
    ) {
        guard UserDefaults.standard.bool(forKey: AppPreferences.autoTranslateImagesKey) else { return }
        guard AppPreferences.imageTranslationService() != nil, let analysis else { return }

        var pending = translatableKeys(analysis: analysis, splicedHTML: splicedHTML)
        pending = pending.filter { states[$0] == nil }

        Task { [weak self] in
            for key in pending {
                guard let self, currentRunToken() == expectedToken else { return }
                await self.translateImage(
                    key: key,
                    analysis: analysis,
                    targetLanguage: targetLanguage,
                    expectedToken: expectedToken,
                    currentRunToken: currentRunToken
                )
                // 限频 1 次/秒
                try? await Task.sleep(for: .seconds(1.1))
            }
        }
    }

    /// 打开邮件后，把**缓存命中**的图片直接恢复成已翻译状态 ——
    /// 不发任何网络请求、不花额度：之前翻过的图，重新打开就是译文。
    func restoreCached(
        analysis: EmailAnalysis?,
        splicedHTML: String?,
        targetLanguage: Locale.Language,
        expectedLoadToken: UUID,
        currentLoadToken: @escaping () -> UUID
    ) {
        guard let analysis, let splicedHTML, let service = AppPreferences.imageTranslationService() else { return }
        let keys = translatableKeys(analysis: analysis, splicedHTML: splicedHTML)
            .filter { states[$0] == nil }

        Task { [weak self] in
            for key in keys {
                guard let self, currentLoadToken() == expectedLoadToken else { return }
                let inlineData: Data? = analysis.decoded.inlineResources[key]?.data
                let (cacheKey, sourceHash) = self.cacheIdentity(
                    key: key,
                    imageData: key.lowercased().hasPrefix("http") ? nil : inlineData,
                    targetLanguage: targetLanguage,
                    service: service
                )
                if let cached = await TranslationCache.shared.lookup(cacheKey, sourceHash: sourceHash),
                   let renderedBase64 = cached[0],
                   let rendered = Data(base64Encoded: renderedBase64) {
                    guard currentLoadToken() == expectedLoadToken else { return }
                    let result = TranslatedImage(
                        imageData: rendered,
                        mimeType: "image/jpeg",
                        detectedText: cached[2],
                        translatedText: cached[1]
                    )
                    self.states[key] = .translated
                    self.results[key] = result
                    self.onStateChange?()
                }
            }
        }
    }

    // MARK: - 内部实现

    private func translatableKeys(analysis: EmailAnalysis, splicedHTML: String?) -> [String] {
        var keys = analysis.decoded.inlineResources
            .filter { $0.value.mimeType.lowercased().hasPrefix("image/") && !$0.value.mimeType.lowercased().contains("gif") }
            .map(\.key)
        if UserDefaults.standard.bool(forKey: AppPreferences.allowsRemoteContentKey),
           let splicedHTML {
            keys += RemoteContentScanner.remoteImageURLs(in: splicedHTML)
        }
        return keys
    }

    private func translateImage(
        key: String,
        analysis: EmailAnalysis?,
        targetLanguage: Locale.Language,
        expectedToken: UUID,
        currentRunToken: @escaping () -> UUID
    ) async {
        guard let analysis else { return }
        // running / translated 时不重复发起（failed 允许重试）
        if states[key] == .running || states[key] == .translated { return }
        guard let service = AppPreferences.imageTranslationService() else {
            states[key] = .failed("未配置")
            onStateChange?()
            onFailure?("图片翻译还没有配置密钥 —— 到 设置 → 翻译（图片翻译）里选择厂商并填写后重试。")
            return
        }

        states[key] = .running
        onStateChange?()
        let started = Date()

        do {
            // 取图：内联图直接取 MIME 字节；外部图（http/https）现下载
            var imageData: Data
            var mimeType: String
            let lowerKey = key.lowercased()
            if lowerKey.hasPrefix("http://") || lowerKey.hasPrefix("https://") {
                guard let url = URL(string: key) else {
                    throw TranslationEngineError.engineFailed("图片链接无效：\(key)")
                }
                let (data, response) = try await URLSession.shared.data(from: url)
                let mime = response.mimeType ?? "application/octet-stream"
                guard mime.lowercased().hasPrefix("image/") else {
                    throw TranslationEngineError.engineFailed("链接指向的不是图片（\(mime)）")
                }
                guard data.count <= 10 * 1024 * 1024 else {
                    throw TranslationEngineError.engineFailed("图片超过 10MB，超出接口限制")
                }
                imageData = data
                mimeType = mime
            } else {
                guard let resource = analysis.decoded.inlineResources[key] else { return }
                imageData = resource.data
                mimeType = resource.mimeType
            }

            trace.notice("图片翻译开始 key=\(key, privacy: .public) 原图 \(imageData.count) 字节 → \(targetLanguage.minimalIdentifier, privacy: .public)")

            // 超过厂商上限就本地压缩；GIF 不压
            if !mimeType.lowercased().contains("gif"), imageData.count > service.maxImageBytes {
                guard let compressed = ImageCompressor.jpegData(
                    fitting: imageData,
                    maxBytes: service.maxImageBytes
                ) else {
                    throw TranslationEngineError.engineFailed(
                        "图片压缩后仍超过大小限制（原图 \(imageData.count / 1024 / 1024)MB）"
                    )
                }
                trace.notice("图片已压缩 \(imageData.count, privacy: .public) → \(compressed.count, privacy: .public) 字节")
                imageData = compressed
                mimeType = "image/jpeg"
            }

            let (cacheKey, imageHash) = cacheIdentity(
                key: key,
                imageData: lowerKey.hasPrefix("http") ? nil : imageData,
                targetLanguage: targetLanguage,
                service: service
            )

            if let cached = await TranslationCache.shared.lookup(cacheKey, sourceHash: imageHash),
               let renderedBase64 = cached[0],
               let rendered = Data(base64Encoded: renderedBase64) {
                let result = TranslatedImage(
                    imageData: rendered,
                    mimeType: "image/jpeg",
                    detectedText: cached[2],
                    translatedText: cached[1]
                )
                guard currentRunToken() == expectedToken else { return }
                trace.notice("图片翻译命中缓存 key=\(key, privacy: .public)")
                results[key] = result
                states[key] = .translated
                onStateChange?()
                return
            }

            let result = try await service.translateImage(
                data: imageData,
                mimeType: mimeType,
                target: targetLanguage
            )
            try Task.checkCancellation()
            guard currentRunToken() == expectedToken else { return }
            trace.notice("图片翻译完成 key=\(key, privacy: .public) 渲染图 \(result.imageData.count) 字节 耗时 \(String(format: "%.1f", Date().timeIntervalSince(started)), privacy: .public)s 识别:\(String((result.detectedText ?? "").prefix(40)), privacy: .public) 译文:\(String((result.translatedText ?? "").prefix(40)), privacy: .public)")

            results[key] = result
            states[key] = .translated
            onStateChange?()

            // 写缓存：0=渲染图 base64，1=译文全文，2=识别的原文
            await TranslationCache.shared.store(
                cacheKey,
                sourceHash: imageHash,
                translations: [
                    0: result.imageData.base64EncodedString(),
                    1: result.translatedText ?? "",
                    2: result.detectedText ?? ""
                ]
            )
            await TranslationCache.shared.purge(policy: AppPreferences.cachePolicy())
        } catch is CancellationError {
            if currentRunToken() == expectedToken {
                states[key] = nil
                onStateChange?()
            }
        } catch {
            guard currentRunToken() == expectedToken else { return }
            let message = (error as? TranslationEngineError)?.description ?? error.localizedDescription
            states[key] = .failed(message)
            onStateChange?()
            onFailure?("图片翻译失败：\(message)")
        }
    }

    /// 图片翻译的缓存身份：消息键 + 内容指纹。
    /// - 内联图：指纹 = **图片字节**的哈希（同一张图换封邮件照样命中）
    /// - 外部图：指纹 = **URL** 的哈希（不下载就无法算内容哈希；URL 通常稳定）
    private func cacheIdentity(
        key: String,
        imageData: Data?,
        targetLanguage: Locale.Language,
        service: ImageTranslationService
    ) -> (cacheKey: CacheKey, sourceHash: String) {
        let fingerprint: Data
        if key.lowercased().hasPrefix("http") {
            fingerprint = Data(key.utf8)
        } else if let imageData {
            fingerprint = imageData
        } else {
            fingerprint = Data(key.utf8)
        }
        let hash = TranslationCache.contentHash(of: fingerprint)
        let cacheKey = CacheKey(
            messageKey: "imgtrans.\(hash)",
            targetLanguage: targetLanguage.minimalIdentifier,
            engineID: service.id,
            pipelineVersion: CacheKey.currentPipelineVersion
        )
        return (cacheKey, hash)
    }
}
