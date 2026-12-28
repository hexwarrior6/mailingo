import Foundation

/// Excludes quoted history before language detection or any translation engine sees it.
/// Original HTML and quote bytes remain untouched for the fidelity pipeline.
public enum ReplyQuotePolicy {
    public static let outlookHistoryAttribute = "data-mailingo-outlook-history"

    private static let attributePattern = try! NSRegularExpression(
        pattern: #"([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
    )
    private static let attributionPattern = try! NSRegularExpression(
        pattern: #"(?i)^On\s+.+(?:wrote|sent):\s*$"#
    )
    private static let dividerPattern = try! NSRegularExpression(
        pattern: #"(?:^|;)\s*border-top\s*:[^;]*\bsolid\b"#
    )
    private static let headerParagraph = try! NSRegularExpression(
        pattern: #"(?i)\A\s*<p(?:\s[^<>]*)?>((?:[^<]|</?(?:a|b|br|em|font|i|o:p|span|strong|u)(?=[\s/>])[^<>]*>)*)</p\s*>"#
    )
    private static let headerFields = [
        ["from", "sent", "subject"],
        ["from", "sent", "to", "subject"],
        ["from", "sent", "cc", "subject"],
        ["from", "sent", "to", "cc", "subject"]
    ]

    /// Annotates only the WebView copy. The divider is found by the same scan
    /// that keeps its history out of translation.
    public static func markOutlookHistoryForRendering(in html: String) -> String {
        guard html.range(of: "<br", options: .caseInsensitive) != nil,
              html.range(of: "border-top", options: .caseInsensitive) != nil
                || html.range(of: "<hr", options: .caseInsensitive) != nil,
              let scan = try? HTMLTokenizer.scan(in: html, detectOutlookHistory: true),
              let marker = scan.outlookHistoryMarker else { return html }
        var rendered = html
        rendered.insert(contentsOf: " \(outlookHistoryAttribute)", at: marker)
        return rendered
    }

    static func isOutlookDivider(name: String, attributes: [String: String]) -> Bool {
        if name == "hr" { return true }
        guard name == "div", let style = attributes["style"] else { return false }
        return dividerPattern.firstMatch(in: style, range: NSRange(style.startIndex..., in: style)) != nil
    }

    /// Word-generated replies sometimes omit Outlook's IDs. Require a divider
    /// immediately followed by an ordered header with nonempty field values.
    static func hasOutlookHeader(in suffix: Substring) -> Bool {
        let sample = String(suffix.prefix(4096))
        guard let paragraph = headerParagraph.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)),
              let range = Range(paragraph.range(at: 1), in: sample) else { return false }
        let lines = sample[range]
            .replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<br(?=[\s/>])[^<>]*>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^<>]+>"#, with: "", options: .regularExpression)
            .components(separatedBy: "\n")
        var labels: [String] = []
        for line in lines {
            let text = HTMLEntities.decode(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = text.firstIndex(of: ":"),
                  !text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            labels.append(text[..<colon].trimmingCharacters(in: .whitespaces).lowercased())
        }
        return headerFields.contains(labels)
    }

    static func attributes(in tag: String) -> [String: String] {
        var values: [String: String] = [:]
        for match in attributePattern.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
            guard let keyRange = Range(match.range(at: 1), in: tag) else { continue }
            for group in 2...4 {
                if let valueRange = Range(match.range(at: group), in: tag) {
                    values[String(tag[keyRange]).lowercased()] = String(tag[valueRange]).lowercased()
                    break
                }
            }
        }
        return values
    }

    static func isQuoteContainer(name: String, attributes: [String: String]) -> Bool {
        if name == "blockquote", attributes["type"] == "cite" { return true }
        let classes = Set((attributes["class"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init))
        return !classes.isDisjoint(with: ["gmail_quote", "gmail_quote_container", "yahoo_quoted", "protonmail_quote", "moz-cite-prefix"])
    }

    /// Outlook puts its header and old body in sibling containers, so the marker
    /// starts a quoted tail rather than just excluding the header element.
    static func startsQuotedTail(_ attributes: [String: String]) -> Bool {
        ["divrplyfwdmsg", "appendonsend"].contains(attributes["id"] ?? "")
    }

    static func currentMessageRuns(in html: String) throws -> [HTMLTokenizer.TextRun] {
        let runs = try HTMLTokenizer.scan(in: html, detectOutlookHistory: true).runs
        let hasStructuredQuote = runs.contains { $0.isReplyQuote }
        var result: [HTMLTokenizer.TextRun] = []
        var quotedTail = false
        for run in runs {
            try Task.checkCancellation()
            guard !run.isReplyQuote, !quotedTail else { continue }
            let lines = html[run.range].components(separatedBy: "\n").map {
                HTMLEntities.decode($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !lines.contains(where: { $0.hasPrefix(">") || isAttribution($0) }) {
                result.append(run)
                continue
            }
            // Plain-text fallback and <pre> replies may put current and quoted
            // lines in one text node. Keep source ranges so splicing stays exact.
            var cursor = run.range.lowerBound
            while cursor < run.range.upperBound {
                let end = html[cursor..<run.range.upperBound].firstIndex(of: "\n") ?? run.range.upperBound
                let range = cursor..<end
                let text = HTMLEntities.decode(String(html[range])).trimmingCharacters(in: .whitespacesAndNewlines)
                if isAttribution(text) {
                    // With structural quotes, only skip attribution: a reply
                    // after the closed quote still belongs to the current sender.
                    if !hasStructuredQuote { quotedTail = true }
                } else if !text.hasPrefix(">"), !quotedTail {
                    result.append(.init(range: range, ancestorTags: run.ancestorTags,
                                        blockAncestor: run.blockAncestor, isReplyQuote: false,
                                        isHiddenPreheader: run.isHiddenPreheader))
                }
                if end == run.range.upperBound { break }
                cursor = html.index(after: end)
            }
        }
        return result
    }

    static func isAttribution(_ text: String) -> Bool {
        attributionPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            || text.range(of: #"^-{2,}\s*(?:Original Message|原始邮件|原始郵件)\s*-{2,}$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }
}
