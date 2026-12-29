import AppKit
import Cache
import EmailCore
import Foundation
import MailIntegration
import os
import SwiftUI
import TranslationCore

/// 邮件解析看板的状态与加载逻辑。
@MainActor
final class InspectorModel: ObservableObject {

    enum EngineChoice: String, CaseIterable, Identifiable {
        case active
        case marker
        case identity

        var id: String { rawValue }

        var label: String {
            switch self {
            case .active: "当前引擎"
            case .marker: "标记替换"
            case .identity: "原样返回"
            }
        }
    }

    /// 当前引擎是不是"看不到上下文"，因而孤立片段会被跳过、保留原文。
    var skipsContextlessOrphans: Bool { !effectiveEngine.hasFullContext }

    /// 当前显示的到底是不是真译文。
    ///
    /// 开发者模式关闭时恒使用正式引擎（Apple 或大模型），所以恒为 true；
    /// 开发者模式下选了「标记替换 / 原样返回」才为 false。
    var isShowingRealTranslation: Bool {
        !DeveloperMode.isOn || engineChoice == .active
    }

    enum LoadState {
        case idle
        case loading
        case failed(String)
        case loaded
    }

    /// 「跟随 Mail 自动切换」的状态。
    enum MailFollowStatus: Equatable {
        case off
        /// 正在跟随，一切正常
        case following
        /// 瞬时状态：Mail 没开、没有阅读窗口、或选中的邮件还没同步过来
        case waiting(String)
        /// 需要用户在系统设置里授权「自动化」
        case permissionDenied
        case failed(String)
    }

    enum TranslationStatus: Equatable {
        case idle
        case running(done: Int, total: Int)
        /// 图片翻译进行中（角标不变化，反馈走横幅——避免一次整页重载）
        case imageRunning
        case failed(String)
    }

    @Published private(set) var state: LoadState = .idle
    @Published private(set) var inspection: EmailInspection?
    @Published private(set) var translationStatus: TranslationStatus = .idle
    @Published private(set) var mailFollowStatus: MailFollowStatus = .off

    /// 缓存命中情况，给开发者面板看。
    enum CacheStatus: Equatable {
        case unknown
        case hit
        case missed
        case stored
        /// 用户点了「重新翻译」，这次没查缓存。
        case bypassed
        /// 原文已是目标语言，已自动跳过翻译（未请求引擎）。
        case skippedSameLanguage
    }
    @Published private(set) var cacheStatus: CacheStatus = .unknown

    /// 是否跟随 Mail 的选中项自动切换。持久化 —— 这是个长期偏好。
    @Published var followsMailSelection: Bool =
        UserDefaults.standard.bool(forKey: InspectorModel.followsMailSelectionKey) {
        didSet {
            UserDefaults.standard.set(followsMailSelection, forKey: Self.followsMailSelectionKey)
            guard oldValue != followsMailSelection else { return }
            if followsMailSelection {
                lastMailSelectionID = nil
                followSuppressed = false
                pollMailSelection()
            } else {
                mailFollowStatus = .off
            }
        }
    }

    static let followsMailSelectionKey = "inspector.followsMailSelection"
    static let closesWithMailKey = "inspector.closesWithMail"
    static let closesWithMailImmediatelyKey = "inspector.closesWithMailImmediately"

    /// 当前邮件的头部元数据（供 Apple Mail 风格的阅读头展示发件人、头像缩写、收件人、时间等）。
    struct EmailHeaderMetadata: Equatable, Sendable {
        var senderName: String
        var senderAddress: String
        var rawFrom: String
        var recipientDisplay: String
        var rawTo: String
        var rawCc: String
        var date: Date?
        var initials: String
        var messageID: String?

        /// 从已解码的邮件头字段构建展示元数据。
        static func parse(
            rawFrom: String,
            rawTo: String,
            rawCc: String,
            date: Date?,
            messageID: String? = nil
        ) -> EmailHeaderMetadata {
            let (senderName, senderAddress) = splitMailbox(rawFrom)
            let recipientDisplay = formatRecipientSummary(rawTo)
            return EmailHeaderMetadata(
                senderName: senderName,
                senderAddress: senderAddress,
                rawFrom: rawFrom.trimmingCharacters(in: .whitespacesAndNewlines),
                recipientDisplay: recipientDisplay,
                rawTo: rawTo.trimmingCharacters(in: .whitespacesAndNewlines),
                rawCc: rawCc.trimmingCharacters(in: .whitespacesAndNewlines),
                date: date,
                initials: makeInitials(from: senderName.isEmpty ? senderAddress : senderName),
                messageID: messageID
            )
        }

        private static func splitMailbox(_ raw: String) -> (name: String, address: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let open = trimmed.firstIndex(of: "<"),
                  let close = trimmed[open...].firstIndex(of: ">") else {
                return (trimmed, trimmed.contains("@") ? trimmed : "")
            }
            var name = trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                name = String(name.dropFirst().dropLast())
            }
            let address = String(trimmed[trimmed.index(after: open)..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (name.isEmpty ? address : name, address)
        }

        private static func formatRecipientSummary(_ rawTo: String) -> String {
            let trimmed = rawTo.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            let parts = trimmed.split(separator: ",").map { splitMailbox(String($0)).name }.filter { !$0.isEmpty }
            return parts.joined(separator: "、")
        }

        private static func makeInitials(from display: String) -> String {
            let cleaned = display
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard let firstScalar = cleaned.unicodeScalars.first else { return "?" }
            // CJK 姓名直接取首字
            if (0x4E00...0x9FFF).contains(firstScalar.value) || (0x3400...0x4DBF).contains(firstScalar.value) {
                return String(firstScalar)
            }
            let words = cleaned
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
            guard let first = words.first?.first else { return String(firstScalar).uppercased() }
            if words.count >= 2, let last = words.last?.first {
                return "\(first)\(last)".uppercased()
            }
            return String(first).uppercased()
        }
    }

    /// 已捕获的邮件（仅用于启动时定位最新邮件与后台补全更完整版本）。
    @Published private(set) var capturedMessages: [StoredMessage] = []
    /// 当前正在看的是哪一封。
    @Published private(set) var currentMessage: StoredMessage?
    /// 当前邮件标题（兼容直接打开的 `.eml` 文件，不仅仅依赖 `currentMessage`）。
    @Published private(set) var currentSubject: String = ""
    /// 当前邮件的头部展示元数据（发件人、收件人、抄送、日期、头像缩写）。
    @Published private(set) var currentHeader: EmailHeaderMetadata?
    /// 当前邮件标题的译文；未翻译完成或无标题时为 `nil`。
    @Published private(set) var translatedSubject: String?

    /// 邮件标题在翻译请求与缓存字典中的保留 ID（正文片段从 0 开始，不冲突，
    /// 且 `EmailInspector.apply` 只查正文片段 ID，不影响 HTML 保真校验）。
    static let subjectSegmentID = -1

    @Published var engineChoice: EngineChoice = .active {
        didSet {
            guard oldValue != engineChoice else { return }
            restartTranslation()
        }
    }

    // MARK: 翻译引擎选择（用户级）

    /// 正式翻译引擎。开发者模式的 marker/identity 三件套不在这里 ——
    /// 那是调试用的，见 `EngineChoice`。
    enum TranslationEngineChoice: String, CaseIterable, Identifiable {
        case apple
        case llm

        var id: String { rawValue }

        var label: String {
            switch self {
            case .apple: "Apple 系统翻译"
            case .llm: "大模型"
            }
        }
    }

    /// 持久化 —— 长期偏好。
    @Published var translationEngineChoice: TranslationEngineChoice = {
        let raw = UserDefaults.standard.string(forKey: "translation.engine")
        return raw.flatMap(TranslationEngineChoice.init(rawValue:)) ?? .apple
    }() {
        didSet {
            guard oldValue != translationEngineChoice else { return }
            UserDefaults.standard.set(translationEngineChoice.rawValue, forKey: Self.translationEngineChoiceKey)
            restartTranslation()
        }
    }

    static let translationEngineChoiceKey = "translation.engine"

    /// 大模型引擎的连接配置，每次访问现读 —— 设置里改字段即刻对下一次翻译生效，
    /// 不需要任何"应用"动作。Key 走钥匙串，其余走 UserDefaults。
    ///
    /// **留空即 DeepSeek**：Base URL / 模型没填（或被清空）时回退官方模板，
    /// 用户必须填的只有一把 API Key。
    var llmConfiguration: LLMTranslationConfiguration {
        let thinkingEnabled = UserDefaults.standard.bool(forKey: Self.llmThinkingEnabledKey)
        return LLMTranslationConfiguration(
            baseURL: Self.setting(Self.llmBaseURLKey).flatMap(URL.init(string:))
                ?? LLMTranslationConfiguration.deepSeekTemplate.baseURL,
            apiKey: KeychainStore.mailingo.get(Self.llmAPIKeyAccount) ?? "",
            model: Self.setting(Self.llmModelKey) ?? LLMTranslationConfiguration.deepSeekTemplate.model,
            timeout: thinkingEnabled ? 90 : 45,
            thinkingEnabled: thinkingEnabled
        )
    }

    static let llmBaseURLKey = "llm.baseURL"
    static let llmModelKey = "llm.model"
    static let llmThinkingEnabledKey = "llm.thinkingEnabled"
    static let llmAPIKeyAccount = "llm.apiKey"

    /// 读设置里的字符串；空串 / 纯空白视为未填写（用户清空过的字段
    /// 在 UserDefaults 里是 ""，不能让回退逻辑失效）。
    private static func setting(_ key: String) -> String? {
        let raw = UserDefaults.standard.string(forKey: key) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: 图片翻译

    /// 单张内联图的翻译状态。键是 Content-ID；**不在字典里 = 未翻译（idle）**。
    enum ImageTranslationState: Sendable, Equatable {
        case running
        case translated
        case failed(String)
    }

    /// 每张内联图的翻译状态 —— 驱动图左上角的角标文案。
    /// 换邮件时整体清空（见 `analyze`）。
    @Published private(set) var imageTranslations: [String: ImageTranslationState] = [:]
    /// 已翻译的图源（渲染好的整图），scheme handler 用它替换原图字节。
    @Published private(set) var translatedImageResults: [String: TranslatedImage] = [:]

    static let imgtransSecretIDKey = "imgtrans.secretId"
    static let imgtransSecretKeyAccount = "imgtrans.secretKey"
    static let autoTranslateImagesKey = "imgtrans.autoTranslate"
    static let imgtransVendorKey = "imgtrans.vendor"
    static let baiduAppIDKey = "imgtrans.baidu.appId"
    static let baiduSecretKeyAccount = "imgtrans.baidu.secretKey"
    /// 与 EmailInspectionView 的「载入远程图片」开关同一份存储。
    static let allowsRemoteContentKey = "inspector.loadRemoteImages"

    /// 图片翻译服务。没配密钥时返回 nil（角标点击后给出配置指引）。
    /// 厂商二选一（腾讯云 / 百度翻译），密钥两侧裁剪空白 —— 粘贴时带进来的
    /// 换行/空格会让签名/令牌必挂。
    var imageTranslationService: ImageTranslationService? {
        let vendor = UserDefaults.standard.string(forKey: Self.imgtransVendorKey) ?? "tencent"
        switch vendor {
        case "baidu":
            // 百度 ait/api 需要两个**配对**凭证：请求体带 APP ID，Bearer 头带 API Key
            let appID = Self.setting(Self.baiduAppIDKey) ?? ""
            let secretKey = (KeychainStore.mailingo.get(Self.baiduSecretKeyAccount) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appID.isEmpty, !secretKey.isEmpty else { return nil }
            return BaiduImageTranslationService(appId: appID, secretKey: secretKey)
        default:
            let secretID = Self.setting(Self.imgtransSecretIDKey) ?? ""
            let secretKey = (KeychainStore.mailingo.get(Self.imgtransSecretKeyAccount) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secretID.isEmpty, !secretKey.isEmpty else { return nil }
            return TencentImageTranslationService(secretId: secretID, secretKey: secretKey)
        }
    }

    /// 角标点击入口：没翻过的开始翻；已翻译的切回原图。
    /// 键 = 图源键：内联图是 Content-ID，外部图是完整 URL。
    func imageAction(for key: String) {
        if imageTranslations[key] == .translated {
            // 切回原图：撤掉图源覆盖与状态即可（角标回到「译」，缓存还在，再点不花钱）
            imageTranslations[key] = nil
            translatedImageResults[key] = nil
            return
        }
        Task { await translateImageTask(key: key) }
    }

    private func translateImageTask(key: String) async {
        guard let analysis else { return }
        // running / translated 时不重复发起（failed 允许重试）
        if imageTranslations[key] == .running || imageTranslations[key] == .translated { return }
        guard let service = imageTranslationService else {
            imageTranslations[key] = .failed("未配置")
            // 角标本身没有弹窗能力，失败原因必须浮到状态横幅上才看得见
            translationStatus = .failed("图片翻译还没有配置密钥 —— 到 设置 → 翻译（图片翻译）里选择厂商并填写后重试。")
            return
        }

        imageTranslations[key] = .running
        // 进行中不再改动角标（改了就触发整页重载）—— 反馈走横幅
        imageRunningCount += 1
        translationStatus = .imageRunning
        let token = runToken
        let started = Date()

        do {
            // 取图：内联图直接取 MIME 字节；外部图（http/https）现下载 ——
            // 用户点「译」或开了自动翻译都是主动行为，不违背远程拦截的默认立场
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

            trace.notice("图片翻译开始 key=\(key, privacy: .public) 原图 \(imageData.count) 字节 → \(self.targetLanguage.minimalIdentifier, privacy: .public)")

            // 超过厂商上限就本地压缩：先限最长边（4096px），再逐级压 JPEG 质量。
            // GIF 不压（压了也没意义，服务端会明确拒绝）。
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

            // 缓存身份：内联图按**图片字节**哈希（同图跨邮件命中）；
            // 外部图按 **URL** 哈希（重开邮件时不下载就能查缓存）
            let (cacheKey, imageHash) = imageCacheIdentity(
                key: key,
                imageData: lowerKey.hasPrefix("http") ? nil : imageData,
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
                guard runToken == token else { return }
                trace.notice("图片翻译命中缓存 key=\(key, privacy: .public)")
                translatedImageResults[key] = result
                imageTranslations[key] = .translated
                imageTranslationDidFinish(success: true)
                return
            }

            let result = try await service.translateImage(
                data: imageData,
                mimeType: mimeType,
                target: targetLanguage
            )
            try Task.checkCancellation()
            guard runToken == token else { return }
            trace.notice("图片翻译完成 key=\(key, privacy: .public) 渲染图 \(result.imageData.count) 字节 耗时 \(String(format: "%.1f", Date().timeIntervalSince(started)), privacy: .public)s 识别:\(String((result.detectedText ?? "").prefix(40)), privacy: .public) 译文:\(String((result.translatedText ?? "").prefix(40)), privacy: .public)")
            imageTranslationDidFinish(success: true)

            translatedImageResults[key] = result
            imageTranslations[key] = .translated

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
            await TranslationCache.shared.purge(policy: cachePolicy)
        } catch is CancellationError {
            if runToken == token { imageTranslations[key] = nil }
            imageTranslationDidFinish(success: false)
            if imageRunningCount <= 0 { translationStatus = .idle }
        } catch {
            guard runToken == token else { return }
            imageTranslations[key] = .failed((error as? TranslationEngineError)?.description ?? error.localizedDescription)
            // 失败原因浮到横幅上 —— 角标自己只会弹回「译」，光看图不知道发生了什么
            imageTranslationDidFinish(success: false)
            translationStatus = .failed("图片翻译失败：\((error as? TranslationEngineError)?.description ?? error.localizedDescription)")
        }
    }

    /// 「图片自动翻译」打开时：翻译落定后把当前邮件所有可翻的图排个队。
    /// 内联图始终参与；**外部图只在远程内容被放行时参与**（拦截中的图
    /// 连显示都没有，替用户去下载违背拦截的立场）。腾讯接口限频 1 次/秒。
    private func maybeAutoTranslateImages() {
        guard UserDefaults.standard.bool(forKey: Self.autoTranslateImagesKey) else { return }
        guard imageTranslationService != nil, let analysis else { return }
        let token = runToken
        var pending = analysis.decoded.inlineResources
            .filter { $0.value.mimeType.lowercased().hasPrefix("image/") && !$0.value.mimeType.lowercased().contains("gif") }
            .map(\.key)
        if UserDefaults.standard.bool(forKey: Self.allowsRemoteContentKey) {
            let remote = (inspection?.splicedHTML).map { RemoteContentScanner.remoteImageURLs(in: $0) } ?? []
            pending.append(contentsOf: remote)
        }
        pending = pending.filter { imageTranslations[$0] == nil }

        Task { [weak self] in
            for key in pending {
                guard let self, self.runToken == token else { return }
                await self.translateImageTask(key: key)
                // 限频 1 次/秒
                try? await Task.sleep(for: .seconds(1.1))
            }
        }
    }

    /// 图片翻译的缓存身份：消息键 + 内容指纹。
    /// - 内联图：指纹 = **图片字节**的哈希（同一张图换封邮件照样命中）
    /// - 外部图：指纹 = **URL** 的哈希（不下载就无法算内容哈希；URL 通常稳定）
    private func imageCacheIdentity(
        key: String,
        imageData: Data?,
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

    /// 正在翻译的图片数量 —— 归零时把横幅交还给空闲状态。
    private var imageRunningCount = 0

    private func imageTranslationDidFinish(success: Bool) {
        imageRunningCount -= 1
        if imageRunningCount > 0 {
            translationStatus = .imageRunning
        } else if success {
            translationStatus = .idle
        }
        // 失败路径的横幅由调用方用具体错误覆盖
    }

    /// 打开邮件后，把**缓存命中**的图片直接恢复成已翻译状态 ——
    /// 不发任何网络请求、不花额度：之前翻过的图，重新打开就是译文。
    /// （没命中缓存的图照常显示「译」角标，等用户手动点。）
    private func restoreCachedImageTranslations(token: UUID) {
        guard let analysis, let inspection, let service = imageTranslationService else { return }
        var keys = analysis.decoded.inlineResources
            .filter { $0.value.mimeType.lowercased().hasPrefix("image/") && !$0.value.mimeType.lowercased().contains("gif") }
            .map(\.key)
        if UserDefaults.standard.bool(forKey: Self.allowsRemoteContentKey) {
            keys += RemoteContentScanner.remoteImageURLs(in: inspection.splicedHTML)
        }
        keys = keys.filter { imageTranslations[$0] == nil }

        Task { [weak self] in
            for key in keys {
                guard let self, self.loadToken == token else { return }
                let inlineData: Data? = self.analysis?.decoded.inlineResources[key]?.data
                let (cacheKey, sourceHash) = self.imageCacheIdentity(
                    key: key,
                    imageData: key.lowercased().hasPrefix("http") ? nil : inlineData,
                    service: service
                )
                if let cached = await TranslationCache.shared.lookup(cacheKey, sourceHash: sourceHash),
                   let renderedBase64 = cached[0],
                   let rendered = Data(base64Encoded: renderedBase64) {
                    let result = TranslatedImage(
                        imageData: rendered,
                        mimeType: "image/jpeg",
                        detectedText: cached[2],
                        translatedText: cached[1]
                    )
                    imageTranslations[key] = .translated
                    translatedImageResults[key] = result
                }
            }
        }
    }

    // MARK: 翻译语言对

    /// 源语言。`nil` = 自动检测（跟网页翻译一致）。
    ///
    /// 持久化 —— 长期偏好。钉住源语言也是**绕过自动检测误判的用户手段**：
    /// 检测器可能把英文邮件认成挪威语（nb），钉住"英语"后检测直接被跳过。
    @Published var sourceLanguage: Locale.Language? =
        InspectorModel.storedLanguage(forKey: InspectorModel.translationSourceLanguageKey) {
        didSet {
            guard oldValue != sourceLanguage else { return }
            UserDefaults.standard.set(
                sourceLanguage.map(\.minimalIdentifier) ?? "",
                forKey: Self.translationSourceLanguageKey
            )
            restartTranslation()
        }
    }

    /// 目标语言。默认简体中文（PRODUCT.md §7），可在翻译菜单里换。
    @Published var targetLanguage: Locale.Language =
        InspectorModel.storedLanguage(forKey: InspectorModel.translationTargetLanguageKey)
            ?? TranslationLanguages.simplifiedChinese {
        didSet {
            guard oldValue != targetLanguage else { return }
            UserDefaults.standard.set(
                targetLanguage.minimalIdentifier,
                forKey: Self.translationTargetLanguageKey
            )
            restartTranslation()
        }
    }

    static let translationSourceLanguageKey = "translation.sourceLanguage"
    static let translationTargetLanguageKey = "translation.targetLanguage"

    /// 从 UserDefaults 读语言标识符；空串 / 缺失返回 nil。
    private static func storedLanguage(forKey key: String) -> Locale.Language? {
        let raw = UserDefaults.standard.string(forKey: key) ?? ""
        return raw.isEmpty ? nil : Locale.Language(identifier: raw)
    }

    /// 系统翻译支持的语言（翻译菜单与设置面板共用的清单）。
    /// bootstrap 时加载一次；设置面板里有手动刷新入口。
    @Published private(set) var supportedLanguages: [Locale.Language] = []

    /// 加载系统支持的语言清单，并把存储的选中值对齐到系统的标识符。
    ///
    /// 系统清单用的是它自己的标识符（`zh`、`zh-TW`…），而我们存储的默认值
    /// 是 `zh-Hans` —— 不对齐的话，菜单里两个语言子菜单都显示不出当前选中项。
    /// 对齐规则：同语言代码下挑标识符最短的那个（`zh` 优先于 `zh-TW`）。
    func refreshSupportedLanguages() async {
        let languages = await TranslationLanguages.supported()
        if let reconciled = reconciled(targetLanguage, in: languages) {
            targetLanguage = reconciled
        }
        if let reconciled = reconciled(sourceLanguage, in: languages) {
            sourceLanguage = reconciled
        }
        supportedLanguages = languages
    }

    /// 把语言对齐到系统支持清单；找不到同语言的项就原样返回。
    private func reconciled(_ language: Locale.Language?, in supported: [Locale.Language]) -> Locale.Language? {
        guard let language, !supported.contains(language) else { return language }
        let code = language.languageCode?.identifier
        return supported
            .filter { $0.languageCode?.identifier == code }
            .min { $0.minimalIdentifier.count < $1.minimalIdentifier.count } ?? language
    }

    private(set) var sourceBytes: Int = 0

    private var analysis: EmailAnalysis?
    private var translationTask: Task<Void, Never>?

    /// 当前正在跑的载入任务。新的一次载入会先取消它 ——
    /// 快速切邮件时要**直接跳到最后一封**，不能把中间每一封都加载完。
    /// 详见 `load(messageID:manual:ignoringCache:)`。
    private var loadTask: Task<Void, Never>?

    /// 载入的代次。每次载入换一个新值；每个 await 回来都要对一次，
    /// 对不上说明自己已经被取代了，什么都不许写。
    ///
    /// 为什么光靠 `cancel()` 不够：取消是协作式的，旧任务可能正卡在某个 await
    /// 上，取消后还要过一会儿才真的退出。中间这段时间足够它把旧邮件的内容
    /// 写进 `inspection`，把用户刚切过去的新邮件盖掉。
    private var loadToken = UUID()

    /// Mail 关掉阅读窗口时，是否也把我们的窗口关掉（轻量化：窗口一关就退出）。
    ///
    /// 默认**开**。它只有在「跟随 Mail」打开时才起作用（信号就来自那次轮询），
    /// 而「跟随 Mail」本身默认是关的 —— 所以不会有人被动地被关窗口。
    @Published var closesWithMail: Bool =
        UserDefaults.standard.object(forKey: InspectorModel.closesWithMailKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(closesWithMail, forKey: Self.closesWithMailKey)
            noViewerStreak = 0
        }
    }

    /// 识别到 Mail 阅读窗口消失时**立即**关窗，不等去抖确认。
    ///
    /// 默认**关**：默认行为要连续几次轮询确认，避免 Mail 一瞬间报不出阅读
    /// 窗口就把我们的窗口收掉。打开后识别到就关 —— 代价是万一 Mail 抖一下，
    /// 窗口会当场消失。
    ///
    /// 只影响"确认几次"，**不影响**「必须曾经见过阅读窗口」那道闸 ——
    /// 那道是正确性而不是延迟，拿掉会误伤"从 Finder 打开翻旧邮件"的场景。
    @Published var closesWithMailImmediately: Bool =
        UserDefaults.standard.bool(forKey: InspectorModel.closesWithMailImmediatelyKey) {
        didSet {
            UserDefaults.standard.set(
                closesWithMailImmediately,
                forKey: Self.closesWithMailImmediatelyKey
            )
            noViewerStreak = 0
        }
    }

    /// 冷启动时 `mailingo://` 带来的目标邮件。
    /// 用来让 `bootstrap` 判断"这次是被横幅拉起来的"，从而不去 load 最近一封。
    private var launchedMessageID: String?

    /// 这次会话里**见到过** Mail 的阅读窗口。
    ///
    /// 这是自动关窗的前置条件，缺了它会误伤：从 Finder 打开 Mailingo 翻看
    /// 已捕获的邮件时，Mail 可能压根没开 —— 那不是"窗口被关掉了"，
    /// 我们不该把用户的窗口收走。
    private var hasSeenMailViewer = false

    /// 连续多少次轮询看到"没有阅读窗口"。用来去抖，避免 Mail 一瞬间的状态
    /// 抖动就把窗口关掉。
    private var noViewerStreak = 0

    /// 连续多少次才认定"Mail 的阅读窗口真的关了"。
    ///
    /// 默认 3 次：轮询间隔 0.5 秒，所以约 1.5 秒确认一次，防止抖动误关。
    /// 开了「立即关闭」就降到 1 次 —— 识别到就关。剩下的延迟只有轮询间隔
    /// 本身（最多 0.5 秒），因为信号只能靠轮询拿到。
    private static let defaultNoViewerStreakThreshold = 3

    private var noViewerStreakThreshold: Int {
        closesWithMailImmediately ? 1 : Self.defaultNoViewerStreakThreshold
    }

    /// 当前正在跑的「问 Mail 选中了哪一封」的查询。
    /// 用来在发起新查询前取消旧的，避免 AppleScript 在串行队列上堆成一串。
    private var selectionQueryTask: Task<MailSelection, Error>?

    /// 邮件目录的监听源。Mail 一交来新邮件就立刻去问选中项（见
    /// `startWatchingMessagesDirectory`）。跟着 App 活到退出，不需要显式取消。
    private var messagesWatcher: DispatchSourceFileSystemObject?

    /// 跟随与载入的轻量追踪。
    ///
    /// 走 os_log 而不是 `ProbeLog` —— 后者每次调用都 `fsync`，高频打点会把主线程拖住。
    /// 看的时候用 `make stream`（就是按 subsystem 过滤的 `log stream`）。
    /// 存在的意义：闪一下这类问题全靠时序，光看代码猜不出来。
    private let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "follow")

    /// 上一次因为"目录有动静"而触发跟随的时间，用来限流。
    private var lastMessagesActivity = Date.distantPast
    /// 每次翻译运行发一个令牌。取消不一定能立刻终止正在 await 的调用，
    /// 所以结果回来时要确认"我还是当前那一次"，否则旧邮件的译文会覆盖新邮件。
    private var runToken = UUID()

    /// 上一次处理过的请求 nonce，用来判断有没有新请求。
    private var lastHandledRequestNonce: String?
    /// 当前显示这封的 Message-ID。
    ///
    /// 用它来判断"同一封邮件是不是来了更完整的版本" ——
    /// Mail 对同一封会回调两次（先空壳、后完整），我们需要悄悄换上完整那份，
    /// 否则内嵌图片会一直是空白。
    private var currentInternetMessageID: String?
    /// 缓存清理策略（用户在设置里改，存在 UserDefaults）。
    static let cacheMaxAgeDaysKey = "cache.maxAgeDays"
    static let cacheMaxSizeMBKey = "cache.maxSizeMB"

    private var cachePolicy: CachePolicy {
        let defaults = UserDefaults.standard
        let days = (defaults.object(forKey: Self.cacheMaxAgeDaysKey) as? Int) ?? CachePolicy.default.maxAgeDays
        let megabytes = (defaults.object(forKey: Self.cacheMaxSizeMBKey) as? Int) ?? CachePolicy.default.maxSizeMB
        return CachePolicy(maxAgeDays: days, maxSizeMB: megabytes)
    }
    /// 上一次从 Mail 读到的选中项，用来判断"选择变了没有"。
    private var lastMailSelectionID: String?
    /// 用户手动选过邮件之后，先别让自动跟随把他拉回去 ——
    /// 直到 Mail 那边的选中项真的变了，才恢复跟随。
    private var followSuppressed = false
    /// messages 目录的上次修改时间，避免每次轮询都全量重读元数据。
    private var lastMessagesDirectoryStamp: Date?

    // MARK: - 启动

    func bootstrap() async {
        // 启动时先按策略清理一次缓存，避免长期不打开设置就一直不清理
        _ = await TranslationCache.shared.purge(policy: cachePolicy)
        startWatchingMessagesDirectory()
        refreshCapturedMessages(force: true)
        // 语言清单是翻译菜单和设置面板共用的，启动时加载一次
        await refreshSupportedLanguages()

        // ★ 被 Mail 横幅拉起来时，要显示的是**用户点的那一封**，不是"最近捕获的
        //   一封"。两个载入同时跑会互相顶掉：被顶掉的那次不会走到
        //   `restartTranslation`，于是"翻译中 0/N"就没人收尾了。
        //
        //   两种到达顺序都覆盖：`launchedMessageID` 管 onOpenURL 先到的情况，
        //   请求文件管 .task 先到的情况（扩展是先写文件、再打开 URL 的）。
        let cameFromBanner = launchedMessageID != nil
            || MessageStore.readPendingRequest() != nil
        if cameFromBanner {
            trace.notice("由 Mail 横幅唤起 → 只载入点的那一封，不抢最近一封")
        } else {
            await loadMostRecent()
        }
        // 启动时自检一次，但**不触发系统下载弹窗** ——
        // 只是把「语言包装了没」这类事实记下来，用户没要求就别打扰他。
        await runDiagnostics(allowDownloadTrigger: false)
    }

    // MARK: - 邮件目录监听

    /// 目录一动就立刻去问 Mail，而不是干等下一次轮询。
    ///
    /// ## 它只在"来了新邮件"时有用 —— 别指望它解决切邮件卡顿
    ///
    /// 实测（2026-09-24，20 秒连续切邮件）**它一次都没触发过**：
    /// Mail 只会为**还没解码过**的邮件调 `decodedMessage`，而这几个来回切的
    /// 邮件早就捕获过了，不会再落盘。所以"在已看过的邮件之间切换"这个场景
    /// 它帮不上忙，真正的原因是主线程被冻住（见 `applyOffMainThread`）。
    ///
    /// 保留它是因为"第一次打开一封新邮件"时确实能快一点：Mail 把它交给扩展、
    /// 扩展落盘，目录就有动静，我们立刻去问一次选中项，比等定时器早。
    ///
    /// 定时器是主力，这个是锦上添花。
    private func startWatchingMessagesDirectory() {
        let directory = SharedPaths.messages
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // O_EVTONLY：只监听事件、不要读权限，也不会阻止卷被卸载
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.messagesDirectoryDidChange() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        messagesWatcher = source
    }

    private func messagesDirectoryDidChange() {
        // 限流。Mail 打开一个会话时会**连着解码好几封**（实测一次能解十几封），
        // 每封都去问一次选中项纯属浪费 —— 反正问回来的是同一个答案。
        let now = Date()
        guard now.timeIntervalSince(lastMessagesActivity) > 0.2 else { return }
        lastMessagesActivity = now
        trace.notice("邮件目录有动静 → 立刻问 Mail 选中了哪一封")

        // 顺带刷新已捕获列表，不必等下一次 timer
        refreshCapturedMessages(force: true)
        pollMailSelection()
    }

    // MARK: - 载入

    /// 载入最近捕获的那封。走缓存 —— 启动时不该为了看一眼就重翻一遍。
    func loadMostRecent() async {
        refreshCapturedMessages(force: true)
        if let newest = capturedMessages.first {
            await load(messageID: newest.id)
        } else {
            state = .idle
        }
    }

    /// 载入指定 ID 的邮件。
    ///
    /// ## 快速切邮件时为什么要「取消上一个」
    ///
    /// 在 Mail 左边点得快的时候，右边必须**直接跳到最后一封**，而不是把中间
    /// 每一封都加载完再跟上。这里用两道闸：
    ///
    /// 1. **取消**上一个载入任务（`loadTask`）。解析是纯 CPU 活，取消掉就不再
    ///    白烧 CPU —— 配合 `EmailInspector.analyze` 里的 `checkCancellation`。
    /// 2. **代次**（`loadToken`）。取消是协作式的：旧任务可能正卡在某个 await 上，
    ///    取消后还要过一会儿才真的退出。所以每个 await 回来都要对一次代次，
    ///    对不上就**什么都不写**，绝不让旧邮件的内容盖掉新邮件的。
    ///
    /// - Parameter manual: 是不是用户手动选的（下拉里点、点横幅、拖文件）。
    ///   手动选过之后要**先别让自动跟随把人拉回去** ——
    ///   否则你刚点开另一封，下一秒就被 Mail 的选中项拽回来。
    /// - Parameter ignoringCache: 见 `retranslate()`。
    func load(messageID: String, manual: Bool = true, ignoringCache: Bool = false) async {
        // 先把上一个载入掐断。注意 `cancel()` 只是"请求取消"，旧任务未必立刻停，
        // 所以下面还要靠代次兜底。
        loadTask?.cancel()

        // 连它派生出来的翻译一起掐。
        //
        // 为什么不能只靠 `restartTranslation()` 去掐：如果这次载入是**在解析
        // 中途**被取消的，它根本没机会走到 `restartTranslation()`，上一封的翻译
        // 就会继续跑，甚至在新邮件已经显示之后才把旧译文写回 `inspection`。
        // 换掉 `runToken` 是把那条路彻底堵死 —— 在途的旧译文回来时对不上号，
        // 只能被丢弃（但它的缓存写入仍然有效，不浪费）。
        // 连同它派生出来的翻译一起掐掉，**并且把进度状态清干净**。
        //
        // ★ 不清会留下一个假的"翻译中 0/N"永远转下去：在途翻译的结果会被
        //   代次守卫丢掉（见 `translate` 里的 runToken 检查），但状态没有任何
        //   代码负责改回来。实测触发过 —— 用户得手动点刷新才能恢复。
        //   守卫挡住过期数据只是半件事，收尾是另一半。
        if translationStatus != .idle {
            trace.notice("载入新邮件 → 丢弃上一次的翻译进度")
        }
        translationTask?.cancel()
        runToken = UUID()
        translationStatus = .idle

        let token = UUID()
        loadToken = token

        trace.notice("load 开始 \(messageID, privacy: .public)（已取消上一个）")

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(
                messageID: messageID,
                manual: manual,
                ignoringCache: ignoringCache,
                token: token
            )
        }
        loadTask = task
        await task.value
    }

    /// 真正干活的那一半。所有 await 回来后都要重新确认自己还是"当前那一次"。
    private func performLoad(
        messageID: String,
        manual: Bool,
        ignoringCache: Bool,
        token: UUID
    ) async {
        if manual { followSuppressed = true }

        let stored = MessageStore.message(id: messageID)

        guard let stored else {
            guard loadToken == token else { return }
            state = .failed("找不到邮件 \(messageID)，可能已经被清理掉了。")
            return
        }
        guard let raw = MessageStore.rawMessage(id: stored.id) else {
            guard loadToken == token else { return }
            state = .failed("邮件 \(messageID) 的原始内容读不出来。")
            return
        }

        // 已经被更新的一次载入取代 → 连 currentMessage 都不要动
        guard loadToken == token else { return }

        currentMessage = stored
        currentSubject = stored.subject
        let parsedHeaders = MIMEHeaders.parse(raw)
        currentHeader = EmailHeaderMetadata.parse(
            rawFrom: stored.from,
            rawTo: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("to", in: parsedHeaders) ?? ""),
            rawCc: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("cc", in: parsedHeaders) ?? ""),
            date: stored.date,
            messageID: stored.id
        )
        translatedSubject = nil
        currentInternetMessageID = stored.internetMessageID
        do {
            try await analyze(data: raw, ignoringCache: ignoringCache, token: token)
        } catch is CancellationError {
            // 被取代了，静默丢弃 —— 这不是错误，是预期行为
            trace.notice("载入被取代 \(messageID, privacy: .public)（已取消，不再落地）")
        } catch {
            guard loadToken == token else { return }
            state = .failed("解析失败：\(error.localizedDescription)")
        }
    }

    /// 用户从「打开 .eml…」选的文件。
    func load(fileURL: URL) async {
        loadTask?.cancel()
        let token = UUID()
        loadToken = token

        currentMessage = nil
        currentInternetMessageID = nil
        currentHeader = nil
        translatedSubject = nil
        do {
            let data = try Data(contentsOf: fileURL)
            let headers = MIMEHeaders.parse(data)
            currentSubject = MIMEHeaders.decodeRFC2047(MIMEHeaders.value("subject", in: headers) ?? "")
            currentHeader = EmailHeaderMetadata.parse(
                rawFrom: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("from", in: headers) ?? ""),
                rawTo: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("to", in: headers) ?? ""),
                rawCc: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("cc", in: headers) ?? ""),
                date: nil,
                messageID: nil
            )
            try await analyze(data: data, ignoringCache: true, token: token)
        } catch is CancellationError {
            // 被取代，静默丢弃
        } catch {
            guard loadToken == token else { return }
            state = .failed("读取失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 从 Mail 来的请求

    /// 处理 `mailingo://translate?id=xxx`。
    func handle(url: URL) {
        guard url.scheme == "mailingo",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = components.queryItems?.first(where: { $0.name == "id" })?.value,
              !id.isEmpty else { return }

        // 记下目标 + 把请求文件消费掉（一次性）。
        // `launchedMessageID` 还要给 bootstrap 用：冷启动时 onOpenURL 与 .task
        // 的先后是不确定的，bootstrap 靠它判断"这次是被横幅拉起来的，
        // 别再去 load 最近一封"。
        launchedMessageID = id
        markCurrentRequestHandled()
        Task { await load(messageID: id) }
    }

    // MARK: - 跟随 Mail 的选中项

    /// 查询 Mail 当前选中的是哪一封，需要的话切过去。
    ///
    /// 用 AppleScript 主动查，而不是靠被动信号：实测被动解码事件里
    /// 59 个相邻间隔有 38 个小于 1.5 秒（滚动列表/预取/打开会话时的批量解码），
    /// 跟"用户打开了哪一封"无关。
    func pollMailSelection() {
        guard followsMailSelection else { return }

        // **单飞**：上一次查询还没回来，这一拍就整个跳过。
        //
        // 为什么不"取消上一次、重新发一次"：查询本身读的就是**此刻**的选中项，
        // 所以上一拍的结果不会过期，没有取消的必要。反过来，取消重发有个致命
        // 后果 —— 当查询比轮询间隔还慢时（Mail 忙、或脚本挂着），每一拍都会把
        // 上一拍取消掉，于是**永远拿不到任何结果**，跟随直接失效。
        // 真正需要"取消上一个"的是**载入**，那个在 `load` 里做。
        guard selectionQueryTask == nil else {
            trace.notice("上一次查询还没回来 → 跳过这一拍（跟随可能因此变慢）")
            return
        }

        let query = Task { try await MailSelectionMonitor.shared.currentSelection() }
        selectionQueryTask = query

        Task { [weak self] in
            guard let self else { return }

            let outcome: Result<MailSelection, Error>
            do {
                outcome = .success(try await query.value)
            } catch {
                outcome = .failure(error)
            }

            // 查询一结束就放开这个槽 —— 后面的载入不该占着它，
            // 否则载入期间的新选中项要等下一次轮询才被发现。
            self.selectionQueryTask = nil

            await self.followSelection(outcome)
        }
    }

    /// 拿到一次查询结果之后该做什么。
    private func followSelection(_ outcome: Result<MailSelection, Error>) async {
        // 查询期间用户可能把「跟随 Mail」关掉了，那就别再切了
        guard followsMailSelection else { return }

        switch outcome {
        case .success(let selection):
            // 见到阅读窗口了 —— 之后它消失才算"被关掉"
            hasSeenMailViewer = true
            noViewerStreak = 0

            // Mail 的选中项变了 → 解除之前的手动抑制
            if selection.internetMessageID != lastMailSelectionID {
                lastMailSelectionID = selection.internetMessageID
                followSuppressed = false
            }

            guard !followSuppressed else {
                if mailFollowStatus != .following {
                    mailFollowStatus = .following
                }
                trace.debug("跟随被抑制（用户手动选过）→ 这次不切")
                return
            }

            guard let message = MessageStore.message(
                matchingInternetMessageID: selection.internetMessageID
            ) else {
                // Mail 选中了，但那封邮件扩展还没收到（刚点开、还在解码）
                let waiting = MailFollowStatus.waiting("Mail 选中的邮件还没同步过来…")
                if mailFollowStatus != waiting {
                    mailFollowStatus = waiting
                }
                return
            }

            if mailFollowStatus != .following {
                mailFollowStatus = .following
            }
            // 稳态（选中的就是当前这封）**刻意不打日志** —— 它每 0.5 秒
            // 就会来一次，打出来只会把真正有用的行淹掉。诊断时"没有 load 开始"
            // 本身就说明是稳态。
            guard message.id != currentMessage?.id else { return }
            // 这一次 `load` 会自动取消上一次载入 —— 所以快速切邮件时
            // 右边是"直接跳到最后一封"，不会把中间每一封都加载完。
            await load(messageID: message.id, manual: false)

        case .failure(let error):
            guard let selectionError = error as? MailSelectionError else {
                let failed = MailFollowStatus.failed(String(describing: error))
                if mailFollowStatus != failed {
                    mailFollowStatus = failed
                }
                return
            }
            switch selectionError {
            case .automationDenied:
                noViewerStreak = 0
                if mailFollowStatus != .permissionDenied {
                    mailFollowStatus = .permissionDenied
                }

            case .noViewer, .mailNotRunning:
                // Mail 的阅读窗口不在了（或 Mail 自己退了）。
                // 这既是"等待"状态，也可能是"该收摊了"的信号。
                //
                // ★ 顺序很重要：**先判要不要收摊，要收就别先设 .waiting**。
                // 窗口的关闭动画有零点几秒，那期间内容还在渲染 ——
                // 先设了状态，用户就会看到"Mail 没有打开阅读窗口"转一下
                // 再消失，正是激进模式要避免的那半秒。
                if mailViewerShouldClose() {
                    closeForMailViewerGone()
                    return
                }
                let waiting = MailFollowStatus.waiting(selectionError.description)
                if mailFollowStatus != waiting {
                    mailFollowStatus = waiting
                }

            default:
                noViewerStreak = 0
                let target: MailFollowStatus = selectionError.isTransient
                    ? .waiting(selectionError.description)
                    : .failed(selectionError.description)
                if mailFollowStatus != target {
                    mailFollowStatus = target
                }
            }
        }
    }

    /// Mail 的阅读窗口不见了 —— 记一次，并判断是否该跟着收摊。
    ///
    /// 两道保险，缺一都会误伤：
    ///
    /// 1. **必须曾经见过阅读窗口**。从 Finder 打开 Mailingo 翻看已捕获的邮件时，
    ///    Mail 可能压根没开 —— 那不是"窗口被关掉"，不该把用户的窗口收走。
    ///    这是**正确性**，不是延迟，所以激进模式也不放开它。
    /// 2. **必须连续几次都是这样**。Mail 在启动、切换、忙碌时都可能一瞬间
    ///    报不出阅读窗口，抖一下就把窗口关掉太粗暴。这是纯速度代价，
    ///    激进模式把它降到 1 次。
    private func mailViewerShouldClose() -> Bool {
        guard closesWithMail, hasSeenMailViewer else { return false }
        noViewerStreak += 1
        return noViewerStreak >= noViewerStreakThreshold
    }

    /// 收摊：关掉自己的窗口（连带退出 App）。
    private func closeForMailViewerGone() {
        let threshold = noViewerStreakThreshold
        noViewerStreak = 0
        hasSeenMailViewer = false   // 关掉之后要重新"见过"才会再触发
        trace.notice("Mail 的阅读窗口关掉了（确认 \(threshold) 次）→ 关闭本窗口")

        // 窗口是 SwiftUI 的 Window 场景在管，AppKit 这边关不了它 ——
        // 发通知让 RootView 用 `dismissWindow(id:)` 收掉（然后 App 会因为
        // 「最后一个窗口关闭即退出」而退出）。
        NotificationCenter.default.post(name: .mailingoCloseMainWindow, object: nil)
    }

    /// 打开「系统设置 → 隐私与安全性 → 自动化」，引导用户授权。
    func openAutomationSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        if let url { NSWorkspace.shared.open(url) }
    }

    /// 轮询 Mail 那边的动静。做两件事：
    ///
    /// 1. **待处理请求** —— 为什么除了 URL scheme 还要轮询：容器 App 可能已经在
    ///    运行，这时 LaunchServices 打开 URL 未必能把请求送进来；而且 appex 是
    ///    沙盒进程，打开 URL 有失败的可能。读一个请求文件是兜底。
    ///
    /// 2. **更完整的版本** —— Mail 对同一封邮件会回调两次：先给"附件还没下载"
    ///    的空壳（内嵌图片是空的），再给完整版。如果当前显示的是空壳，
    ///    这里要悄悄换上完整那份，否则图片一直是空白。
    func pollPendingRequest() {
        refreshCapturedMessages()
        upgradeToMoreCompleteVersionIfNeeded()

        guard let request = MessageStore.readPendingRequest(),
              request.nonce != lastHandledRequestNonce else { return }

        lastHandledRequestNonce = request.nonce
        MessageStore.clearPendingRequest()
        Task { await load(messageID: request.messageID) }
    }

    /// 当前显示的是空壳版本时，换成同一封里最完整的那份。
    private func upgradeToMoreCompleteVersionIfNeeded() {
        guard let current = currentMessage,
              let internetMessageID = currentInternetMessageID,
              let best = MessageStore.mostComplete(forInternetMessageID: internetMessageID),
              best.id != current.id,
              best.byteCount > current.byteCount
        else { return }

        Task { await load(messageID: best.id) }
    }

    private func markCurrentRequestHandled() {
        lastHandledRequestNonce = MessageStore.readPendingRequest()?.nonce
        MessageStore.clearPendingRequest()
    }

    // MARK: - 已捕获列表

    func refreshCapturedMessages(force: Bool = false) {
        let directory = SharedPaths.messages
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path)
        let stamp = attributes?[.modificationDate] as? Date

        if !force, let stamp, stamp == lastMessagesDirectoryStamp {
            return
        }
        lastMessagesDirectoryStamp = stamp
        capturedMessages = MessageStore.all()
    }

    // MARK: - 翻译

    /// 生效引擎：开发者模式下允许临时切到「标记替换 / 原样返回」检查切片；
    /// 选「当前引擎」（默认）或关闭开发者模式时，始终使用用户在设置里选的正式引擎（Apple 或大模型）。
    private var effectiveEngine: TranslationEngine {
        if DeveloperMode.isOn {
            switch engineChoice {
            case .active: break
            case .marker: return MarkerTranslationEngine()
            case .identity: return IdentityTranslationEngine()
            }
        }
        switch translationEngineChoice {
        case .apple: return AppleTranslationEngine()
        case .llm: return LLMTranslationEngine(configuration: llmConfiguration)
        }
    }

    /// 开发者模式开关变化时调用：引擎的选择范围变了，需要重翻一次。
    func developerModeDidChange() {
        restartTranslation()
    }

    /// - Parameter ignoringCache: 见 `retranslate()`。
    func restartTranslation(ignoringCache: Bool = false) {
        translationTask?.cancel()
        guard let analysis else { return }

        let engine = effectiveEngine
        translationTask = Task { [weak self] in
            guard let self else { return }
            await self.translate(analysis: analysis, engine: engine, ignoringCache: ignoringCache)
        }
    }

    /// 「重新翻译」：**绕过缓存**，强制走一遍引擎。
    ///
    /// 缓存让重复翻译变成空操作，所以必须留一个真正的强制入口 ——
    /// 否则用户碰到一个翻坏的译文就没有任何手段纠正它了。
    ///
    /// 重翻的是**你正在看的那一封**，不是"最新捕获的那封"：
    /// 会话里来回好几封时，点一下 ↻ 就被拽到别的邮件上会很意外。
    /// 同时先刷一次列表，好让 Mail 后来补上的完整版能被读到。
    func retranslate() async {
        refreshCapturedMessages(force: true)
        guard let id = currentMessage?.id else {
            // 正在看导入的 .eml（或还没载入任何邮件）：就地把当前分析重翻一遍
            restartTranslation(ignoringCache: true)
            return
        }
        await load(messageID: id, ignoringCache: true)
    }

    private func translate(
        analysis: EmailAnalysis,
        engine: TranslationEngine,
        ignoringCache: Bool = false
    ) async {
        let token = UUID()
        runToken = token
        translatedSubject = nil
        let segments = analysis.segments
        let trimmedSubject = currentSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjectSegment: TranslationSegment? = trimmedSubject.isEmpty ? nil : TranslationSegment(
            id: Self.subjectSegmentID,
            kind: .heading,
            sourceText: trimmedSubject,
            range: trimmedSubject.startIndex..<trimmedSubject.endIndex,
            coreRange: trimmedSubject.startIndex..<trimmedSubject.endIndex,
            ancestorTags: ["title"]
        )

        // 引擎看不到上下文时，把孤立虚词剔出去（保留原文）——
        // 翻错比不翻更糟。LLM 有上下文，这类片段交给它翻。
        let bodySegments = engine.hasFullContext
            ? segments
            : segments.filter { !$0.isContextlessOrphan }
        let engineSegments = (subjectSegment.map { [$0] } ?? []) + bodySegments

        guard !engineSegments.isEmpty else {
            guard runToken == token else { return }
            // `apply` 只可能因被取代而抛；`translate` 本身不抛，就地消化
            guard let applied = try? await applyOffMainThread(translations: [:], to: analysis)
            else { return }
            inspection = applied
            translationStatus = .failed("这封邮件没有提取到可翻译的片段")
            return
        }

        // ── 同语种短路 ──────────────────────────────────────────
        // 邮件本身已是目标语言时直接展示原文，不浪费 LLM 额度，也避免 Apple 翻译报
        // "不支持的语言对"。用户显式点「重新翻译」（⌘R）时会绕过此跳过，保留强制入口。
        if !ignoringCache,
           isShowingRealTranslation,
           LanguageDetector.isAlreadyTargetLanguage(
               segments: engineSegments,
               sourceLanguage: sourceLanguage,
               targetLanguage: targetLanguage
           ) {
            guard runToken == token else { return }
            trace.notice(
                "原文已是目标语言（\(self.targetLanguage.minimalIdentifier, privacy: .public)）→ 跳过翻译"
            )
            if inspection == nil,
               let applied = try? await applyOffMainThread(translations: [:], to: analysis) {
                guard runToken == token else { return }
                inspection = applied
            }
            translatedSubject = nil
            translationStatus = .idle
            cacheStatus = .skippedSameLanguage
            maybeAutoTranslateImages()
            return
        }

        // ── 查缓存 ──────────────────────────────────────────────
        // 身份优先用 Message-ID（同一封邮件的两次交付落到同一个键），
        // 内容指纹用 HTML 哈希（HTML 变了就重翻）。
        let sourceHash = TranslationCache.contentHash(of: analysis.originalHTML)
        let messageKey = currentInternetMessageID.map(MIMEHeaders.normalizeMessageID) ?? sourceHash
        let cacheKey = CacheKey(
            messageKey: messageKey,
            sourceLanguage: sourceLanguage?.minimalIdentifier,
            targetLanguage: targetLanguage.minimalIdentifier,
            engineID: engine.id,
            pipelineVersion: CacheKey.currentPipelineVersion
        )

        if !ignoringCache,
           let cached = await TranslationCache.shared.lookup(cacheKey, sourceHash: sourceHash),
           !cached.isEmpty {
            // 守卫要在 await **之后**再对一次：apply 要分词，一封 287 KB 的
            // 邮件就要几百毫秒，中间足够用户切走，过期结果绝不能落地。
            guard let applied = try? await applyOffMainThread(translations: cached, to: analysis)
            else { return }
            guard runToken == token else { return }
            inspection = applied
            translatedSubject = cached[Self.subjectSegmentID]
            translationStatus = .idle
            cacheStatus = .hit
            maybeAutoTranslateImages()

            // 兼容旧缓存：正文已命中但尚未存标题译文时，仅补翻标题并回填缓存，
            // 不浪费额度重翻整封正文，也不必抬高 pipelineVersion 导致图片缓存失效。
            if let subjectSegment, cached[Self.subjectSegmentID] == nil {
                if let translatedOnlySubject = try? await engine.translate(
                    segments: [subjectSegment],
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    progress: { _, _ in }
                ),
                   let subjectText = translatedOnlySubject.first(where: { $0.id == Self.subjectSegmentID })?.targetText {
                    var updated = cached
                    updated[Self.subjectSegmentID] = subjectText
                    await TranslationCache.shared.store(cacheKey, sourceHash: sourceHash, translations: updated)
                    if runToken == token {
                        translatedSubject = subjectText
                    }
                }
            }
            return
        }
        cacheStatus = ignoringCache ? .bypassed : .missed

        translationStatus = .running(done: 0, total: engineSegments.count)

        do {
            let translated = try await engine.translate(
                segments: engineSegments,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                progress: { [weak self] done, total in
                    Task { @MainActor in
                        // 同样要按代次过滤：被取代的那次翻译还在跑时，
                        // 它的进度不该盖到新邮件头上
                        guard let self, self.runToken == token else { return }
                        self.translationStatus = .running(done: done, total: total)
                    }
                }
            )

            try Task.checkCancellation()
            guard runToken == token else {
                trace.notice("译文被丢弃：翻译期间发生了新的载入（不是同一封）")
                return
            }

            let translations = Dictionary(uniqueKeysWithValues: translated.map { ($0.id, $0.targetText) })

            // 写缓存，然后按用户策略清理（超过天数或超过大小就淘汰最久未用的）
            await TranslationCache.shared.store(cacheKey, sourceHash: sourceHash, translations: translations)
            await TranslationCache.shared.purge(policy: cachePolicy)
            guard runToken == token else { return }
            cacheStatus = .stored

            let applied = try await applyOffMainThread(translations: translations, to: analysis)
            guard runToken == token else { return }
            inspection = applied
            translatedSubject = translations[Self.subjectSegmentID]
            translationStatus = .idle
            maybeAutoTranslateImages()
        } catch is CancellationError {
            // 用户切了引擎或换了邮件，静默丢弃。
            //
            // 但"翻译中…"这个状态不能就这么留着：被取代时新的一次翻译会在它
            // 自己开始时重设状态，可万一是**被取消而没人接手**（比如引擎切走了、
            // 却没有新的载入），界面就会永远转下去。
            if runToken == token { translationStatus = .idle }
        } catch {
            guard runToken == token else { return }
            // 失败时仍然把原文渲染出来，并把原因讲清楚 ——
            // 总比一个空窗格好，用户至少能看到邮件内容。
            //
            // 用 `try?`：这里已经在 catch 里、而 `translate` 本身不抛，
            // 所以只能就地消化。apply 唯一的失败原因是被取代 —— 那就什么都不写。
            guard let applied = try? await applyOffMainThread(translations: [:], to: analysis)
            else { return }
            guard runToken == token else { return }
            inspection = applied
            translationStatus = .failed(Self.describe(error))
        }
    }

    // MARK: - 自检

    @discardableResult
    func runDiagnostics(allowDownloadTrigger: Bool) async -> TranslationDiagnostics.Report? {
        guard let analysis, !analysis.segments.isEmpty else { return nil }

        let report = await TranslationDiagnostics.probe(
            segments: analysis.segments,
            target: targetLanguage,
            engine: effectiveEngine,
            allowDownloadTrigger: allowDownloadTrigger
        )

        DiagnosticLog.append(report.text, label: "翻译链路自检（引擎：\(effectiveEngine.displayName)）")
        return report
    }

    // MARK: - 内部

    private func analyze(data: Data, ignoringCache: Bool = false, token: UUID) async throws {
        guard loadToken == token else { return }
        state = .loading

        let started = Date()
        trace.notice("解析开始 \(self.currentMessage?.id ?? "?", privacy: .public)（\(data.count / 1024) KB）")

        let analysis = try await analyzeOffMainThread(data)
        trace.notice("解析完成 \(self.currentMessage?.id ?? "?", privacy: .public)  用时 \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        // 解析是这段里最耗时的一步（MIME 解码 + HTML 分词）。回来之后必须
        // 重新确认自己还是"当前那一次"，否则旧邮件会盖掉用户已经切过去的新邮件。
        try Task.checkCancellation()
        guard loadToken == token else { return }

        // 先用原样结果占位，再用引擎的结果替换。
        //
        // 注意顺序：**占位算好之前不能离开 .loading**。否则那 1.5 秒里
        // state 是 .loaded、而 inspection 还是上一封的 —— 界面就会显示
        // 上一封的内容，正是"一闪而过"那种观感。
        let placeholder = try await applyOffMainThread(translations: [:], to: analysis)
        guard loadToken == token else { return }

        self.analysis = analysis
        self.sourceBytes = data.count
        self.inspection = placeholder
        self.state = .loaded
        // 图片翻译状态是**按邮件**的：换邮件整体清空，角标从「译」重新开始
        imageTranslations = [:]
        translatedImageResults = [:]
        trace.notice("load 落地 \(self.currentMessage?.id ?? "?", privacy: .public) → 界面切到这一封")
        restartTranslation(ignoringCache: ignoringCache)
        // 清空之后，把**缓存命中**的图片直接恢复成已翻译状态 ——
        // 之前翻过的图，重新打开就是译文，不花任何额度
        restoreCachedImageTranslations(token: token)
    }

    /// 把解析挪到后台跑，并且**让它跟着当前任务一起被取消**。
    ///
    /// 用 `Task.detached` 是因为解析是纯 CPU 活，不该占主线程
    /// （`InspectorModel` 是 `@MainActor`）。但 detached 的任务
    /// **不会继承父任务的取消** —— 光 `await` 它的 `.value`，父任务被取消时
    /// 它照样跑到底。所以这里显式把两者接起来：父任务一取消，
    /// `onCancel` 就把 detached 任务也取消掉，`analyze` 里的
    /// `checkCancellation` 随即抛出。这样快速切邮件时，旧的解析会真的停，
    /// 而不是白烧一遍 CPU 再把结果丢掉。
    private func analyzeOffMainThread(_ data: Data) async throws -> EmailAnalysis {
        let task = Task.detached(priority: .userInitiated) {
            try EmailInspector.analyze(rawMessage: data)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 把译文写回 HTML 并做保真自检 —— **必须挪到后台**。
    ///
    /// `EmailInspector.apply` 是纯函数，但**很贵，而且贵得不显眼**：
    /// 实测一封 287 KB HTML 的邮件要 **1.55 秒**（切片 + 两遍标签序列比对）。
    /// 它跑在主 actor 上，会把整个界面连同轮询定时器一起冻住 —— 表现就是
    /// "点别的邮件没反应，要等它转完才切过去"。
    ///
    /// 每封邮件它会被调用两次（先用空译文占位、译文回来再写一次），
    /// 所以那封邮件实际冻了约 3 秒。
    ///
    /// **可以取消**：`apply` 里最贵的是保真自检的两趟分词（每份 HTML 一趟），
    /// 一封 287 KB 的邮件要 ~785 ms。用户切走后这份结果就没用了，取消掉能
    /// 立刻把那半个核还回来。`textRuns` / `tagSequence` 里都埋了取消检查。
    private func applyOffMainThread(
        translations: [Int: String],
        to analysis: EmailAnalysis
    ) async throws -> EmailInspection {
        let task = Task.detached(priority: .userInitiated) {
            try EmailInspector.apply(translations: translations, to: analysis)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func describe(_ error: Error) -> String {
        // 语言包下载确认框被取消 —— 系统抛的是原始错误串
        // 「Error Domain=NSCocoaErrorDomain Code=3072 …」，得翻成人话
        // 并指路：横幅右边就是「重试」按钮。
        if TranslationEngineError.isCancelledLanguagePackDownload(error) {
            return "语言包尚未安装，下载确认框被取消 —— 点「重试」，在系统弹窗里确认下载即可（只需一次）；也可以在 设置 → 翻译语言包 里提前安装。"
        }
        if let engineError = error as? TranslationEngineError {
            return engineError.description
        }
        return String(describing: error)
    }
}

/// 诊断日志落盘。
///
/// 位置和探针日志放一起，这样"扩展有没有拿到邮件"和"翻译有没有通"
/// 两件事在同一个地方看。
enum DiagnosticLog {

    static var directory: URL { SharedPaths.logs }

    static var translationURL: URL { directory.appendingPathComponent("translation-selftest.log") }

    static func append(_ text: String, label: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let stamp = ISO8601DateFormatter().string(from: Date())
        let header = """

        ══════════════════════════════════════════════════
        [\(stamp)] \(label)
        ══════════════════════════════════════════════════

        """
        let payload = Data((header + text).utf8)

        if let handle = try? FileHandle(forWritingTo: ensureFile()) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: payload)
        }
    }

    private static func ensureFile() -> URL {
        let url = translationURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        return url
    }
}
