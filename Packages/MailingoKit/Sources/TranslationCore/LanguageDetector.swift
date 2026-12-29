import EmailCore
import Foundation
import NaturalLanguage
import Translation

/// 源语言检测。
///
/// 用 `NLLanguageRecognizer`（NaturalLanguage）而不是让翻译引擎自己判断：
/// 本地、免费、无权限、快，而且**我们**能拿到检测结果用于缓存 key 和 UI 提示。
public enum LanguageDetector {

    /// 低于这个置信度就不下结论，返回 nil 交给引擎自己检测 ——
    /// 猜错源语言比不猜更糟（会翻出莫名其妙的语言）。
    private static let minimumConfidence = 0.35

    /// 采样上限。标题、按钮这类短文本用 NLLanguageRecognizer 判定极不稳定
    /// （"OK" 几乎可以是任何语言），所以拼多段、给足样本。
    private static let sampleLimit = 2000

    /// 从一组片段里检测源语言。
    public static func detect(in segments: [TranslationSegment]) -> Locale.Language? {
        var sample = ""
        for segment in segments {
            sample += segment.sourceText
            sample += "\n"
            if sample.count >= sampleLimit { break }
        }

        // 样本太短就别猜了
        guard sample.count >= 12 else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)

        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard let (language, confidence) = hypotheses.first,
              confidence >= minimumConfidence else {
            return nil
        }

        return Locale.Language(identifier: language.rawValue)
    }

    /// 纯文本版本，给测试和调试用。
    public static func detect(inText text: String) -> Locale.Language? {
        guard text.count >= 12 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard let (language, confidence) = hypotheses.first,
              confidence >= minimumConfidence else { return nil }
        return Locale.Language(identifier: language.rawValue)
    }

    // MARK: - 同语种跳过判定（保守策略：宁可多翻，不漏翻含外语内容的邮件）

    /// 判断两个语言是否属于同一目标语言。
    ///
    /// 中文需要区分简/繁体文字体系（`zh`/`zh-Hans`/`zh-CN` 归一为 `Hans`，
    /// `zh-Hant`/`zh-TW`/`zh-HK` 归一为 `Hant`），避免把繁体邮件当成简体跳过；
    /// 其余语种按主语言码比对（`en`/`en-US`/`en-GB` 视为同语种）。
    public static func isSameLanguage(_ lhs: Locale.Language, _ rhs: Locale.Language) -> Bool {
        guard let lhsCode = lhs.languageCode?.identifier,
              let rhsCode = rhs.languageCode?.identifier,
              lhsCode == rhsCode else {
            return false
        }
        if lhsCode == "zh" {
            return canonicalScript(of: lhs) == canonicalScript(of: rhs)
        }
        return true
    }

    /// 整封邮件是否已经属于目标语言、可以安全跳过翻译。
    ///
    /// 保守原则（不漏翻）：
    /// 1. 用户显式钉住源语言时，直接以源/目标是否同语种为准；
    /// 2. 自动检测时，全文须以高置信度（`>= 0.80`）命中目标语言；
    /// 3. 逐段扫描防御中英混排：只要存在高置信度（`>= 0.75`）且长度足够（`>= 30` 字母）
    ///    的其他语种段落，或者 CJK 目标下出现多段/高比例非 CJK 字母，一律不跳过。
    public static func isAlreadyTargetLanguage(
        segments: [TranslationSegment],
        sourceLanguage: Locale.Language?,
        targetLanguage: Locale.Language
    ) -> Bool {
        if let sourceLanguage {
            return isSameLanguage(sourceLanguage, targetLanguage)
        }
        guard !segments.isEmpty else { return false }

        var sample = ""
        for segment in segments {
            sample += segment.sourceText
            sample += "\n"
            if sample.count >= sampleLimit { break }
        }

        let totalLetters = sample.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard totalLetters >= 6 else { return false }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let (topLanguage, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.80,
              isSameLanguage(Locale.Language(identifier: topLanguage.rawValue), targetLanguage) else {
            return false
        }

        let targetCode = targetLanguage.languageCode?.identifier
        let isCJKTarget = (targetCode == "zh" || targetCode == "ja" || targetCode == "ko")
        var totalCJK = 0
        var totalOtherLetters = 0
        var pureOtherSegments = 0

        for segment in segments {
            var segCJK = 0
            var segOther = 0
            for scalar in segment.sourceText.unicodeScalars {
                if isCJKScalar(scalar.value) {
                    segCJK += 1
                } else if CharacterSet.letters.contains(scalar) {
                    segOther += 1
                }
            }
            totalCJK += segCJK
            totalOtherLetters += segOther

            if isCJKTarget, segOther >= 12, segCJK == 0 {
                pureOtherSegments += 1
            }

            if segCJK + segOther >= 30 {
                let segmentRecognizer = NLLanguageRecognizer()
                segmentRecognizer.processString(segment.sourceText)
                if let (segLang, segConf) = segmentRecognizer.languageHypotheses(withMaximum: 1).first,
                   segConf >= 0.75,
                   !isSameLanguage(Locale.Language(identifier: segLang.rawValue), targetLanguage) {
                    return false
                }
            }
        }

        if isCJKTarget {
            if pureOtherSegments >= 3 {
                return false
            }
            if totalOtherLetters >= 120,
               Double(totalOtherLetters) > Double(max(1, totalCJK)) * 0.6 {
                return false
            }
        }

        return true
    }

    private static func canonicalScript(of language: Locale.Language) -> String? {
        language.script?.identifier
            ?? Locale.Language(identifier: language.maximalIdentifier).script?.identifier
    }

    private static func isCJKScalar(_ value: UInt32) -> Bool {
        (0x4E00...0x9FFF).contains(value)
            || (0x3400...0x4DBF).contains(value)
            || (0x3040...0x30FF).contains(value)
            || (0xAC00...0xD7AF).contains(value)
    }
}

/// 语言相关的常量与便利。
public enum TranslationLanguages {
    /// 默认目标语言（PRODUCT.md §7）。用户可以在翻译菜单里换成别的。
    public static let simplifiedChinese = Locale.Language(identifier: "zh-Hans")

    /// 系统翻译支持的全部语言，按显示名（中文 locale）排序。
    ///
    /// 翻译菜单和设置面板的语言清单都从这来。注意"支持"≠"已安装"：
    /// 装没装要看 `LanguageAvailability.status(from:to:)`（设置面板逐行显示）。
    /// 标识符是系统自己的写法（比如 `zh`、`zh-TW`、`en-GB`），调用方要拿
    /// 存储的选中值与这份清单对齐，不能假设清单里一定有 `zh-Hans`。
    public static func supported() async -> [Locale.Language] {
        let languages = await LanguageAvailability().supportedLanguages
        return languages.sorted { displayName(for: $0) < displayName(for: $1) }
    }

    /// 把语言显示成人类可读的名字，用于 UI。
    public static func displayName(for language: Locale.Language, locale: Locale = Locale(identifier: "zh-Hans")) -> String {
        locale.localizedString(forIdentifier: language.minimalIdentifier)
            ?? language.minimalIdentifier
    }
}
