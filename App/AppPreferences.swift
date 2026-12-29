import Cache
import Foundation
import TranslationCore

/// 集中管理 App 层的 `UserDefaults` 键名、Keychain 账户名与配置组装。
///
/// 视图（`@AppStorage`）和模型（`InspectorModel` / 各协调器）统一引用这里的常量，
/// 避免魔法字符串散落在多个文件里造成读写不一致。
enum AppPreferences {

    // MARK: - 阅读与 Mail 联动

    static let followsMailSelectionKey = "inspector.followsMailSelection"
    static let closesWithMailKey = "inspector.closesWithMail"
    static let closesWithMailImmediatelyKey = "inspector.closesWithMailImmediately"
    static let allowsRemoteContentKey = "inspector.loadRemoteImages"
    static let showSegmentsKey = "inspector.showSegments"
    static let displayModeKey = "inspector.displayMode"

    // MARK: - 文本翻译与语言对

    static let translationEngineChoiceKey = "translation.engine"
    static let translationSourceLanguageKey = "translation.sourceLanguage"
    static let translationTargetLanguageKey = "translation.targetLanguage"

    // MARK: - 大模型配置

    static let llmBaseURLKey = "llm.baseURL"
    static let llmModelKey = "llm.model"
    static let llmThinkingEnabledKey = "llm.thinkingEnabled"
    static let llmAPIKeyAccount = "llm.apiKey"

    // MARK: - 图片翻译配置

    static let imgtransSecretIDKey = "imgtrans.secretId"
    static let imgtransSecretKeyAccount = "imgtrans.secretKey"
    static let autoTranslateImagesKey = "imgtrans.autoTranslate"
    static let imgtransVendorKey = "imgtrans.vendor"
    static let baiduAppIDKey = "imgtrans.baidu.appId"
    static let baiduSecretKeyAccount = "imgtrans.baidu.secretKey"

    // MARK: - 缓存清理策略

    static let cacheMaxAgeDaysKey = "cache.maxAgeDays"
    static let cacheMaxSizeMBKey = "cache.maxSizeMB"

    // MARK: - 强类型读取辅助

    /// 读设置里的字符串；空串 / 纯空白视为未填写（用户清空过的字段
    /// 在 UserDefaults 里是 ""，不能让回退逻辑失效）。
    static func trimmedString(forKey key: String, defaults: UserDefaults = .standard) -> String? {
        let raw = defaults.string(forKey: key) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 从 UserDefaults 读语言标识符；空串 / 缺失返回 nil。
    static func storedLanguage(forKey key: String, defaults: UserDefaults = .standard) -> Locale.Language? {
        guard let raw = defaults.string(forKey: key), !raw.isEmpty else { return nil }
        return Locale.Language(identifier: raw)
    }

    /// 缓存清理策略（用户在设置里改，存在 UserDefaults）。
    static func cachePolicy(defaults: UserDefaults = .standard) -> CachePolicy {
        let days = (defaults.object(forKey: cacheMaxAgeDaysKey) as? Int) ?? CachePolicy.default.maxAgeDays
        let megabytes = (defaults.object(forKey: cacheMaxSizeMBKey) as? Int) ?? CachePolicy.default.maxSizeMB
        return CachePolicy(maxAgeDays: days, maxSizeMB: megabytes)
    }

    /// 大模型引擎的连接配置，每次访问现读 —— 设置里改字段即刻对下一次翻译生效，
    /// 不需要任何"应用"动作。Key 走钥匙串，其余走 UserDefaults。
    ///
    /// **留空即 DeepSeek**：Base URL / 模型没填（或被清空）时回退官方模板，
    /// 用户必须填的只有一把 API Key。
    static func llmConfiguration(defaults: UserDefaults = .standard) -> LLMTranslationConfiguration {
        let thinkingEnabled = defaults.bool(forKey: llmThinkingEnabledKey)
        return LLMTranslationConfiguration(
            baseURL: trimmedString(forKey: llmBaseURLKey, defaults: defaults).flatMap(URL.init(string:))
                ?? LLMTranslationConfiguration.deepSeekTemplate.baseURL,
            apiKey: KeychainStore.mailingo.get(llmAPIKeyAccount) ?? "",
            model: trimmedString(forKey: llmModelKey, defaults: defaults)
                ?? LLMTranslationConfiguration.deepSeekTemplate.model,
            timeout: thinkingEnabled ? 90 : 45,
            thinkingEnabled: thinkingEnabled
        )
    }

    /// 图片翻译服务。没配密钥时返回 nil（角标点击后给出配置指引）。
    /// 厂商二选一（腾讯云 / 百度翻译），密钥两侧裁剪空白 —— 粘贴时带进来的
    /// 换行/空格会让签名/令牌必挂。
    static func imageTranslationService(defaults: UserDefaults = .standard) -> ImageTranslationService? {
        let vendor = defaults.string(forKey: imgtransVendorKey) ?? "tencent"
        switch vendor {
        case "baidu":
            // 百度 ait/api 需要两个**配对**凭证：请求体带 APP ID，Bearer 头带 API Key
            let appID = trimmedString(forKey: baiduAppIDKey, defaults: defaults) ?? ""
            let secretKey = (KeychainStore.mailingo.get(baiduSecretKeyAccount) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appID.isEmpty, !secretKey.isEmpty else { return nil }
            return BaiduImageTranslationService(appId: appID, secretKey: secretKey)
        default:
            let secretID = trimmedString(forKey: imgtransSecretIDKey, defaults: defaults) ?? ""
            let secretKey = (KeychainStore.mailingo.get(imgtransSecretKeyAccount) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secretID.isEmpty, !secretKey.isEmpty else { return nil }
            return TencentImageTranslationService(secretId: secretID, secretKey: secretKey)
        }
    }
}
