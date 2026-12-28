import Foundation

/// 从 HTML 里挑出"值得翻译"的文本节点。
///
/// 产出的是**区间**而不是字符串副本 —— 区间指向原始 HTML，切片阶段直接用它替换。
enum SegmentExtractor {

    /// 单个片段的最大长度。超长的多半是 base64 数据或畸形内容。
    private static let maxSegmentLength = 4000

    /// 孤立虚词清单。
    ///
    /// 这些词的共同点是：**脱离语境就没有确定的译法**。
    /// 当它们被行内标签从句子中间切开时（`<b>9:00</b> to <b>11:00</b>` 里的 `to`），
    /// 无上下文的引擎（Apple 翻译）翻出来往往是错的 —— 翻错比不翻更糟，
    /// 所以这类片段整段保留原文，交给有上下文的引擎（LLM）去处理。
    ///
    /// 只收**虚词**，不收实义词：`save` / `next` / `no` 这些即使很短也可能是
    /// 按钮文字，必须照常翻译（它们通常独占一个块，见 `isFragment` 的判断）。
    private static let orphanTokens: Set<String> = [
        // 介词
        "to", "at", "of", "in", "on", "for", "by", "with", "from", "into", "onto",
        "upon", "about", "above", "below", "over", "under", "between", "among",
        "during", "before", "after", "since", "until", "till", "per", "via", "vs",
        "through", "within", "without", "against", "toward", "towards", "across",
        // 冠词 / 限定词
        "the", "a", "an", "this", "that", "these", "those", "some", "any", "each",
        "every", "both", "either", "neither", "such", "same", "other", "another",
        // 连词
        "and", "or", "nor", "but", "so", "if", "then", "than", "because", "while",
        "when", "where", "whether", "though", "although", "unless", "yet",
        // 代词
        "it", "its", "he", "she", "they", "them", "their", "his", "her", "our",
        "your", "my", "we", "you", "us", "who", "whom", "whose", "which", "what",
        // 助动词 / 系动词
        "is", "are", "was", "were", "be", "been", "being", "am", "has", "have",
        "had", "do", "does", "did", "will", "would", "shall", "should", "can",
        "could", "may", "might", "must",
        // 否定 / 副词性小品词
        "not", "no", "as", "also", "only", "just", "even", "still", "too", "very",
        "up", "out", "off", "down", "back", "away", "here", "there",
        // 序数后缀（`14<sup>th</sup>` 这类）
        "st", "nd", "rd", "th",
        // 常见缩写
        "etc", "eg", "ie", "aka", "vs"
    ]

    static func extract(from html: String) throws -> [TranslationSegment] {
        let runs = try ReplyQuotePolicy.currentMessageRuns(in: html)
        var segments: [TranslationSegment] = []

        for (index, run) in runs.enumerated() {
            if run.isHiddenPreheader { continue }
            let raw = html[run.range]

            // ── 去掉前后空白：空白必须留在原位，不能交给翻译引擎
            //    （引擎会把它们吃掉，导致 `word</b> <i>word` 之间的空格消失）
            guard let firstNonWS = raw.firstIndex(where: { !$0.isWhitespace }),
                  let lastNonWS = raw.lastIndex(where: { !$0.isWhitespace }) else { continue }
            let coreRange = firstNonWS..<raw.index(after: lastNonWS)

            let decoded = sanitizeInvisiblePadding(
                HTMLEntities.decode(String(raw[coreRange]))
            )

            guard shouldTranslate(decoded) else { continue }

            // 注意这里用的是**全部文本节点**（runs）而不是已过滤的片段：
            // ` to ` 的邻居 `9:00` 是纯数字、本身不会成为片段，
            // 但它恰恰是判断"我在句子中间"的关键证据。
            let isOrphan = isFragment(runs: runs, at: index) && isOrphanToken(decoded)

            segments.append(
                TranslationSegment(
                    id: segments.count,
                    kind: SegmentKind.infer(from: run.ancestorTags),
                    sourceText: decoded,
                    range: run.range,
                    coreRange: coreRange,
                    ancestorTags: run.ancestorTags,
                    blockAncestor: run.blockAncestor?.tag,
                    isContextlessOrphan: isOrphan
                )
            )
        }

        return segments
    }

    // MARK: - 孤立片段判定

    /// 这个文本节点是不是"被行内标签从一段话里切出来的"。
    ///
    /// 判据：同一个**块级容器**里还有紧邻的文本节点。
    /// 独占一个块（例如 `<button>No</button>`）的文本不算片段 ——
    /// 那种短词是有完整语境的（它自己就是一句话）。
    private static func isFragment(runs: [HTMLTokenizer.TextRun], at index: Int) -> Bool {
        // 比的是**元素身份**（含 elementID），不是标签名 ——
        // `<p>to</p><p>to</p>` 里两个 p 名字相同但是不同段落，不能算兄弟。
        guard let block = runs[index].blockAncestor else { return false }
        if index > 0, runs[index - 1].blockAncestor == block { return true }
        if index + 1 < runs.count, runs[index + 1].blockAncestor == block { return true }
        return false
    }

    /// 是不是清单里的虚词。
    ///
    /// 限制为纯 ASCII 字母：中文不存在"虚词被标签切开"这种问题，
    /// 而 CJK 短词（"的"、"和"）单独翻也是对的。
    private static func isOrphanToken(_ text: String) -> Bool {
        let normalized = text.lowercased()
        guard !normalized.isEmpty, normalized.count <= 10 else { return false }
        guard normalized.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
        return orphanTokens.contains(normalized)
    }

    // MARK: - 不可见填充清洗

    /// 营销邮件常在预览摘要或隐藏节点末尾填充数百个不可见字符
    /// （如 `&#8199;&#847; ` / `&shy;` / `&zwnj;` / 零宽空格）来挤掉收件箱预览。
    /// 直接送给小参数 LLM 会导致复读退化或段落编号错位，因此提取文本时剥离这些噪音，
    /// 同时保留正文里的常规空格、单次 `&nbsp;` 和 emoji 内部 ZWJ（U+200D）。
    private static let invisiblePaddingScalars: Set<UInt32> = [
        0x00AD, // SOFT HYPHEN (&shy;)
        0x034F, // COMBINING GRAPHEME JOINER (&#847;)
        0x200B, // ZERO WIDTH SPACE
        0x200C, // ZERO WIDTH NON-JOINER (&zwnj;)
        0x2060, // WORD JOINER
        0xFEFF  // ZERO WIDTH NO-BREAK SPACE / BOM
    ]

    private static let figureSpaceRunPattern = try! NSRegularExpression(
        pattern: #"(?:\u2007[\s\u00A0]*){2,}"#
    )

    private static let edgeTrimSet: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(charactersIn: "\u{00A0}\u{2007}\u{200D}")
        return set
    }()

    static func sanitizeInvisiblePadding(_ text: String) -> String {
        var filteredScalars = String.UnicodeScalarView()
        filteredScalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if !invisiblePaddingScalars.contains(scalar.value) {
                filteredScalars.append(scalar)
            }
        }
        var cleaned = String(filteredScalars)
        if cleaned.contains("\u{2007}") {
            let fullRange = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = figureSpaceRunPattern.stringByReplacingMatches(
                in: cleaned,
                range: fullRange,
                withTemplate: " "
            )
        }
        return cleaned.trimmingCharacters(in: edgeTrimSet)
    }

    // MARK: - 基本过滤

    /// 过滤掉"没有翻译价值"的片段。
    ///
    /// 宁可少翻几个（比如纯数字的表格单元格），也不要把 URL、跟踪参数、
    /// 纯符号送进翻译引擎 —— 那既浪费额度，又会把不该改的东西改坏。
    private static func shouldTranslate(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        guard text.count <= maxSegmentLength else { return false }

        // 至少要有一个字母（涵盖 CJK，因为 CJK 字符 isLetter 为 true）。
        // 这样纯数字、纯符号、纯空白都会被跳过。
        guard text.contains(where: { $0.isLetter }) else { return false }

        // 纯 URL 不翻
        let lower = text.lowercased()
        let looksLikeURL = (lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www."))
            && !text.contains(where: { $0.isWhitespace })
        if looksLikeURL { return false }

        // 裸域名（可带路径）不翻：`github.com`、`github.com/ntngale/messenger`。
        // Apple Mail 会把正文里的链接转成"富链接卡片"，卡片的标题文字正是这种裸域名。
        // 它们进翻译引擎没有意义，更要命的是会进入语言检测的样本 —— 实测一行
        // `github.com` 就能把 `NLLanguageRecognizer` 对整封英文邮件的判定从
        // en(0.997) 带偏成 nb(0.362)，刚好越过置信度门槛，最终报出
        // "不支持的语言对：nb → zh"（nb→zh 系统翻译本来就不支持）。
        if looksLikeBareDomain(text) { return false }

        // 裸邮箱地址不翻（不含空白的单独一个 a@b.c）
        if !text.contains(where: { $0.isWhitespace }),
           text.filter({ $0 == "@" }).count == 1,
           text.contains(".") {
            return false
        }

        return true
    }

    /// 是不是"没有协议前缀的域名（可带路径）"：`github.com`、`arxiv.org`、
    /// `mail.ntu.edu.sg`、`github.com/ntngale/messenger`。
    ///
    /// 判据刻意保守：不含空白、域名本体全部由 ASCII 字母 / 数字 / 连字符 / 点
    /// 组成、至少两段、末段（近似 TLD）至少两个纯字母。这样 `e.g.`（末段只有
    /// 1 个字母）、版本号 `1.2.3`（末段非纯字母）、带空格的普通文本都不会被误伤。
    private static func looksLikeBareDomain(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace }) else { return false }

        // 去掉路径部分（第一个 `/` 及其后），只看域名本体
        let host = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)[0]

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last,
              tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty
                && label.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
        }
    }
}
