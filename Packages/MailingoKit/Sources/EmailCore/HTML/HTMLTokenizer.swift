import Foundation

/// 单遍 HTML tokenizer。
///
/// ## 为什么不用 DOM
///
/// 方案 §4.4 的核心决定：**不把 HTML 解析成 DOM 再序列化回去**。
/// 任何序列化器都会重排属性顺序、补全/删除标签、改写实体、规范化空白 ——
/// 保真度必然受损，而邮件 HTML 恰恰是"靠畸形标签和表格撑起排版"的重灾区。
///
/// 所以这里只做一件事：**给每个文本节点标出它在原始字符串里的精确区间**。
/// 之后只替换这些区间，其余字节一个都不碰。
///
/// 同时维护一个开放标签栈，用来给每个文本节点附上上下文（heading / link / tableCell…），
/// 这些信息将来喂给 LLM 能提高语气和术语的准确性。
struct HTMLTokenizer {

    /// 一个文本节点。
    struct TextRun {
        /// 在原始 HTML 中的完整区间（含前后空白）。
        let range: Range<String.Index>
        /// 祖先标签名，由内到外。
        let ancestorTags: [String]
        /// 最近的**块级**祖先元素（`p` / `td` / `li` / `div` …）。
        ///
        /// 判断两个文本节点是不是"同一个段落里被行内标签切开的兄弟"。
        /// 这个信息同时也是将来喂给 LLM 做上下文分组的依据。
        let blockAncestor: BlockContext?
        /// Explicit mail-client quote containers, not ordinary blockquotes.
        let isReplyQuote: Bool
        /// Permanently hidden email preheader containers (`display:none` + preview-only signals).
        let isHiddenPreheader: Bool

        init(
            range: Range<String.Index>,
            ancestorTags: [String],
            blockAncestor: BlockContext?,
            isReplyQuote: Bool,
            isHiddenPreheader: Bool = false
        ) {
            self.range = range
            self.ancestorTags = ancestorTags
            self.blockAncestor = blockAncestor
            self.isReplyQuote = isReplyQuote
            self.isHiddenPreheader = isHiddenPreheader
        }
    }

    /// 一个块级容器的**身份**。
    ///
    /// 必须带 `elementID` 而不是只比标签名：`<p>to</p><p>to</p>` 里两个 `p`
    /// 名字相同却是**不同的**段落，各自的 `to` 都是完整语境，不能算兄弟。
    /// elementID 递增分配，保证每个开启的元素天然拥有唯一标识，避免全文档遍历字符距离导致 O(n²) 耗时。
    struct BlockContext: Equatable {
        let tag: String
        let elementID: Int
    }

    /// 标签栈里的一项。
    private struct OpenElement {
        let name: String
        let id: Int
        let isReplyQuote: Bool
        let isHiddenPreheader: Bool
    }

    private static let displayNonePattern = try! NSRegularExpression(
        pattern: #"(?:^|;)\s*display\s*:\s*none\b"#
    )
    private static let displayNoneImportantPattern = try! NSRegularExpression(
        pattern: #"(?:^|;)\s*display\s*:\s*none\s*!\s*important\b"#
    )
    private static let hiddenPreheaderStylePattern = try! NSRegularExpression(
        pattern: #"(?:^|;)\s*(?:opacity\s*:\s*0(?:\.0+)?(?:\s|;|!|$)|visibility\s*:\s*hidden\b|color\s*:\s*transparent\b|font-size\s*:\s*(?:0|1)(?:px|pt|em|rem)?(?:\s|;|!|$))"#
    )

    /// 区分「永久隐藏的邮件预览摘要（preheader）」和「响应式隐藏块（如 desktop_hide）」。
    /// 响应式块在窄窗下会经由 `@media` 恢复显示，不能跳过；
    /// 真正的 preheader 同时具备 `display: none` 与不可恢复/预览专用信号。
    static func isHiddenPreheaderElement(attributes: [String: String]) -> Bool {
        guard let style = attributes["style"],
              displayNonePattern.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)) != nil else {
            return false
        }
        let styleRange = NSRange(style.startIndex..., in: style)
        if displayNoneImportantPattern.firstMatch(in: style, range: styleRange) != nil {
            return true
        }
        if hiddenPreheaderStylePattern.firstMatch(in: style, range: styleRange) != nil {
            return true
        }
        let idAndClass = (attributes["id"] ?? "") + " " + (attributes["class"] ?? "")
        return idAndClass.contains("preheader")
            || idAndClass.contains("preview_text")
            || idAndClass.contains("preview-text")
            || idAndClass.contains("previewtext")
    }

    /// 自闭合 / 空元素：不入栈。
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    /// 块级元素：它们划分"文本块"。
    ///
    /// 判断依据是"这个标签会不会开启一个新的文本容器"。
    /// 注意 `table` / `tr` 也算了进去 —— 单元格文字所在的是 `td`，
    /// 而 `td` 本来就在里面，所以取"最内层"的那个就能拿到 `td`。
    private static let blockLevelElements: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "center",
        "dd", "details", "div", "dl", "dt", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "li",
        "main", "nav", "ol", "p", "pre", "section", "summary", "table",
        "tbody", "td", "tfoot", "th", "thead", "tr", "ul"
    ]

    /// 内容不能当普通文本处理的元素。
    /// `script` / `style` 不是给人看的；`title` 对邮件正文无意义（方案 §4.4 默认跳过）；
    /// `textarea` 内容里的 `<` 也不该被当标签。这些元素的内容整体跳过。
    private static let skippedContentElements: Set<String> = [
        "script", "style", "title", "textarea"
    ]

    /// 取出所有文本节点。
    ///
    /// 可以取消：这是一趟 O(n) 扫描，一封 287 KB 的 HTML 要 ~380 ms。
    /// 调用方（App 在快速切邮件时）会在结果不再需要时取消它，
    /// 所以这里每隔一段就查一次，让旧的活能提前停。
    static func textRuns(in html: String) throws -> [TextRun] {
        try scan(in: html, detectOutlookHistory: false).runs
    }

    static func scan(in html: String, detectOutlookHistory: Bool) throws -> (
        runs: [TextRun], outlookHistoryMarker: String.Index?
    ) {
        let utf8 = html.utf8
        var runs: [TextRun] = []
        var stack: [OpenElement] = []
        var i = utf8.startIndex
        var quotedTail = false
        var outlookHistoryMarker: String.Index?
        var nextElementID = 0

        // 按 UTF-8 字节扫描 `<` / `>`，绝不按 Swift `Character`（扩展字素簇）扫描：
        // 许多邮件在 `<div style="display:none">` 紧后面直接放 U+034F（Combining Grapheme Joiner），
        // Swift 会把 `>` 与 `\u{034F}` 合并成单个 Character，导致 `firstIndex(of: ">")` 跳过开标签的 `>`、
        // 吞掉整个 `</div>`，把后续整封邮件都错留在隐藏 preheader 栈内。
        while i < utf8.endIndex {
            try Task.checkCancellation()
            let byte = utf8[i]

            guard byte == ltByte else {
                // ── 文本节点：一路走到下一个 '<'
                //
                // 单个文本节点可能很长（一封信的正文就是一整段），所以这里也
                // 要查取消 —— 光靠外层的"每个 token 查一次"在一段超长文本里
                // 会漏掉。按字节数计数，而不是每字节都查（那会把扫描拖慢）。
                var j = i
                var scanned = 0
                while j < utf8.endIndex, utf8[j] != ltByte {
                    j = utf8.index(after: j)
                    scanned += 1
                    if scanned >= 8192 {
                        try Task.checkCancellation()
                        scanned = 0
                    }
                }
                runs.append(TextRun(
                    range: i..<j,
                    ancestorTags: stack.map(\.name),
                    blockAncestor: stack.last { blockLevelElements.contains($0.name) }
                        .map { BlockContext(tag: $0.name, elementID: $0.id) },
                    isReplyQuote: quotedTail || stack.contains { $0.isReplyQuote },
                    isHiddenPreheader: stack.contains { $0.isHiddenPreheader }
                ))
                i = j
                continue
            }

            // ── 注释：整段跳过
            if utf8HasPrefix(utf8, at: i, bytes: commentOpenBytes) {
                if let end = findCommentEnd(in: utf8, from: i) {
                    i = end
                } else {
                    i = utf8.endIndex
                }
                continue
            }

            // ── DOCTYPE / 处理指令 / CDATA：跳到 '>'
            if utf8HasPrefix(utf8, at: i, bytes: bangOpenBytes)
                || utf8HasPrefix(utf8, at: i, bytes: piOpenBytes) {
                if let gt = utf8[i...].firstIndex(of: gtByte) {
                    i = utf8.index(after: gt)
                } else {
                    i = utf8.endIndex
                }
                continue
            }

            // ── 标签
            guard let gt = utf8[i...].firstIndex(of: gtByte) else {
                // 落单的 '<' 没有闭合：当普通文本处理，别把后面的内容整段吃掉
                runs.append(TextRun(
                    range: i..<utf8.endIndex,
                    ancestorTags: stack.map(\.name),
                    blockAncestor: stack.last { blockLevelElements.contains($0.name) }
                        .map { BlockContext(tag: $0.name, elementID: $0.id) },
                    isReplyQuote: quotedTail || stack.contains { $0.isReplyQuote },
                    isHiddenPreheader: stack.contains { $0.isHiddenPreheader }
                ))
                break
            }

            let afterLt = utf8.index(after: i)
            let afterGt = utf8.index(after: gt)
            let inner = html[afterLt..<gt]   // 不含 '<' 和 '>'
            let isClosing = afterLt < gt && utf8[afterLt] == slashByte

            if isClosing {
                let nameStart = utf8.index(after: afterLt)
                let name = tagName(from: html[nameStart..<gt])
                // 宽松闭合：往下找最近的同名标签，把它及其内层一起弹出。
                // 真实邮件里标签经常不配对，严格的栈会越走越歪。
                if let idx = stack.lastIndex(where: { $0.name == name }) {
                    stack.removeSubrange(idx...)
                }
            } else {
                let isSelfClosing = afterLt < gt && utf8[utf8.index(before: gt)] == slashByte
                let bodyEnd = isSelfClosing ? utf8.index(before: gt) : gt
                let name = tagName(from: html[afterLt..<bodyEnd])
                let opensContainer = !isSelfClosing && !voidElements.contains(name) && !name.isEmpty
                let attributes = opensContainer ? ReplyQuotePolicy.attributes(in: String(inner)) : [:]

                if detectOutlookHistory, !quotedTail,
                   opensContainer || name == "hr",
                   ReplyQuotePolicy.isOutlookDivider(name: name, attributes: attributes),
                   !stack.contains(where: { $0.isReplyQuote || $0.name == "blockquote" || $0.name == "head" }),
                   ReplyQuotePolicy.hasOutlookHeader(in: html[afterGt...]) {
                    // Insert the display marker immediately after the tag name, including for <hr/>.
                    outlookHistoryMarker = utf8.index(afterLt, offsetBy: name.utf8.count)
                    quotedTail = true
                }

                if opensContainer {
                    // 用递增 elementID 作为这个元素的唯一身份
                    if ReplyQuotePolicy.startsQuotedTail(attributes) { quotedTail = true }
                    nextElementID += 1
                    stack.append(OpenElement(
                        name: name, id: nextElementID,
                        isReplyQuote: ReplyQuotePolicy.isQuoteContainer(name: name, attributes: attributes),
                        isHiddenPreheader: Self.isHiddenPreheaderElement(attributes: attributes)
                    ))

                    if skippedContentElements.contains(name) {
                        // 内容整体跳过，但要先把这一段"消化"掉，
                        // 否则里面的 '<' 会被误判成标签。
                        if let closeRange = findClosingTag(name, in: html, from: afterGt) {
                            // 弹出刚压入的这个标签
                            if stack.last?.name == name { stack.removeLast() }
                            i = closeRange
                            continue
                        } else {
                            // 没有闭合标签：保守起见不消费内容，按普通标签继续
                            if stack.last?.name == name { stack.removeLast() }
                        }
                    }
                }
            }

            i = afterGt
        }

        return (runs, outlookHistoryMarker)
    }

    /// 骨架：把所有文本节点替换成同一个占位符，其余字节原样保留。
    ///
    /// 用来做保真自检 —— 切片前后骨架必须完全一致，等价于
    /// 「非文本字节 100% 未变」这条 §6 的强断言。
    static func skeleton(of html: String, placeholder: Character = "\u{FFFC}") throws -> String {
        skeleton(from: try textRuns(in: html), in: html, placeholder: placeholder)
    }

    /// 从**已经算好的**文本节点拼骨架。
    ///
    /// 存在的意义就是省掉重复分词：保真自检既要骨架、又要文本内容，
    /// 两者来自同一趟 `textRuns`。早先 `skeleton(of:)` 内部自己再跑一趟，
    /// 于是一封 287 KB 的邮件白烧了 380 ms —— 实测那一趟占了整个
    /// `apply` 的四分之一。
    ///
    /// 传进来的 `runs` 必须来自同一份 `html`，否则拼出来的骨架没有意义。
    static func skeleton(
        from runs: [TextRun],
        in html: String,
        placeholder: Character = "\u{FFFC}"
    ) -> String {
        var out = ""
        out.reserveCapacity(html.count)
        var cursor = html.startIndex
        for run in runs {
            out += html[cursor..<run.range.lowerBound]
            out.append(placeholder)
            cursor = run.range.upperBound
        }
        out += html[cursor...]
        return out
    }

    /// 标签序列（含属性原文），用于断言结构未变。
    static func tagSequence(in html: String) throws -> [String] {
        let utf8 = html.utf8
        var tags: [String] = []
        var i = utf8.startIndex

        while i < utf8.endIndex {
            try Task.checkCancellation()
            guard let lt = utf8[i...].firstIndex(of: ltByte) else { break }

            if utf8HasPrefix(utf8, at: lt, bytes: commentOpenBytes) {
                if let end = findCommentEnd(in: utf8, from: lt) {
                    tags.append(String(html[lt..<end]))
                    i = end
                } else { break }
                continue
            }

            guard let gt = utf8[lt...].firstIndex(of: gtByte) else { break }
            let afterGt = utf8.index(after: gt)
            tags.append(String(html[lt..<afterGt]))
            i = afterGt
        }
        return tags
    }

    // MARK: - 辅助

    private static let ltByte = UInt8(ascii: "<")
    private static let gtByte = UInt8(ascii: ">")
    private static let slashByte = UInt8(ascii: "/")
    private static let dashByte = UInt8(ascii: "-")
    private static let commentOpenBytes: [UInt8] = [UInt8(ascii: "<"), UInt8(ascii: "!"), UInt8(ascii: "-"), UInt8(ascii: "-")]
    private static let bangOpenBytes: [UInt8] = [UInt8(ascii: "<"), UInt8(ascii: "!")]
    private static let piOpenBytes: [UInt8] = [UInt8(ascii: "<"), UInt8(ascii: "?")]

    private static func utf8HasPrefix(_ utf8: String.UTF8View, at start: String.Index, bytes: [UInt8]) -> Bool {
        var cursor = start
        for expected in bytes {
            guard cursor < utf8.endIndex, utf8[cursor] == expected else { return false }
            cursor = utf8.index(after: cursor)
        }
        return true
    }

    /// 找到注释闭合 `-->` 之后的 UTF-8 索引（不受紧随其后的组合字符影响）。
    private static func findCommentEnd(in utf8: String.UTF8View, from openStart: String.Index) -> String.Index? {
        guard var cursor = utf8.index(openStart, offsetBy: commentOpenBytes.count, limitedBy: utf8.endIndex) else {
            return nil
        }
        while cursor < utf8.endIndex {
            if utf8[cursor] == dashByte {
                let second = utf8.index(after: cursor)
                if second < utf8.endIndex, utf8[second] == dashByte {
                    let third = utf8.index(after: second)
                    if third < utf8.endIndex, utf8[third] == gtByte {
                        return utf8.index(after: third)
                    }
                }
            }
            cursor = utf8.index(after: cursor)
        }
        return nil
    }

    /// 从 `<div class="x">` 的 `div class="x"` 里取 `div`，统一小写。
    private static func tagName(from body: Substring) -> String {
        var name = ""
        for ch in body {
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ":" {
                name.append(ch)
            } else {
                break
            }
        }
        return name.lowercased()
    }

    /// 找到 `</name ...>` 结束后的位置（大小写不敏感，按 UTF-8 扫描避免 `>` 与组合字符合并）。
    private static func findClosingTag(
        _ name: String,
        in html: String,
        from start: String.Index
    ) -> String.Index? {
        let utf8 = html.utf8
        let targetBytes = Array(name.lowercased().utf8)
        var cursor = start

        while cursor < utf8.endIndex {
            guard let lt = utf8[cursor...].firstIndex(of: ltByte) else { return nil }
            let slash = utf8.index(after: lt)
            guard slash < utf8.endIndex else { return nil }
            if utf8[slash] == slashByte {
                var idx = utf8.index(after: slash)
                var matched = true
                for expected in targetBytes {
                    guard idx < utf8.endIndex else { matched = false; break }
                    var b = utf8[idx]
                    if b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") { b += 32 }
                    if b != expected { matched = false; break }
                    idx = utf8.index(after: idx)
                }
                if matched {
                    let boundaryOK: Bool = {
                        guard idx < utf8.endIndex else { return true }
                        let b = utf8[idx]
                        let isAlpha = (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
                            || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                        let isDigit = b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
                        return !isAlpha && !isDigit
                    }()
                    if boundaryOK, let gt = utf8[idx...].firstIndex(of: gtByte) {
                        return utf8.index(after: gt)
                    }
                }
            }
            cursor = slash
        }
        return nil
    }
}
