import XCTest
@testable import EmailCore

final class ReplyQuoteTests: XCTestCase {
    func testAppleQuotesAreExcludedButInlineRepliesRemain() throws {
        let html = "<p>Current answer</p><div>On Monday, Alex wrote:</div><blockquote type='cite'><p>Old question</p><blockquote type='cite'>Older question</blockquote></blockquote><p>Another current answer</p>"
        XCTAssertEqual(try texts(html), ["Current answer", "Another current answer"])
    }

    func testClientQuoteContainersAndTokenMatching() throws {
        for client in ["gmail_quote", "gmail_quote_container", "yahoo_quoted", "protonmail_quote"] {
            XCTAssertEqual(try texts("<p>New reply</p><div CLASS='other \(client)'><p>History</p></div>"), ["New reply"])
        }
        XCTAssertEqual(try texts("<div class='not_gmail_quote'>Current body</div>"), ["Current body"])
    }

    func testOutlookHeaderStartsHistoryAcrossSiblings() throws {
        XCTAssertEqual(try texts("<p>Current reply</p><div id=divRplyFwdMsg><b>From:</b> Alex</div><p>Old reply</p>"), ["Current reply"])
    }

    func testWordOutlookHistoryIsSkippedAndOnlyRenderingCopyIsMarked() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "outlook-word-reply", withExtension: "html", subdirectory: "Fixtures"))
        let html = try String(contentsOf: fixture, encoding: .utf8)
        let raw = Data("Content-Type: text/html; charset=utf-8\r\n\r\n\(html)".utf8)
        let analysis = try EmailInspector.analyze(rawMessage: raw)
        XCTAssertEqual(analysis.segments.map(\.sourceText), ["The maintenance starts tomorrow at 10 AM.", "Operations team"])
        let inspection = try EmailInspector.apply(translations: [0: "维护将于明天上午 10 点开始。"], to: analysis)
        XCTAssertTrue(inspection.fidelity.nonTextBytesIdentical)
        XCTAssertTrue(inspection.splicedHTML.contains("The original notice lists the systems affected by maintenance."))
        for source in [analysis.originalHTML, inspection.splicedHTML] {
            let marker = ReplyQuotePolicy.outlookHistoryAttribute
            XCTAssertFalse(source.contains(marker))
            let rendered = ReplyQuotePolicy.markOutlookHistoryForRendering(in: source)
            XCTAssertTrue(rendered.contains("<div \(marker) style=\"border:none;border-top:solid"))
            XCTAssertEqual(rendered.replacingOccurrences(of: " \(marker)", with: ""), source)
        }
    }

    func testOutlookHorizontalRuleAndRecipientFields() throws {
        let html = "<p>Current reply</p><hr/><p><b>FROM:</b> Alex<br>Sent: Monday<br>To: Casey<br>Cc: Taylor<br>Subject: Previous message</p><p>History</p>"
        XCTAssertEqual(try texts(html), ["Current reply"])
        XCTAssertTrue(ReplyQuotePolicy.markOutlookHistoryForRendering(in: html)
            .contains("<hr \(ReplyQuotePolicy.outlookHistoryAttribute)/>"))
    }

    func testOutlookDividerRequiresAnOrderedAndCompleteHeader() throws {
        for html in [
            "<hr><p>From: The support team</p><p>Current reply</p>",
            "<hr><p>From: Alex<br>Subject: Current topic<br>Sent: Monday</p><p>Current reply</p>",
            "<hr><p>From: Alex<br>Sent: &nbsp;<br>Subject: Current topic</p><p>Current reply</p>",
            "<p>From: Alex<br>Sent: Monday<br>Subject: Current topic</p><p>Current reply</p>",
            "<blockquote><hr><p>From: Alex<br>Sent: Monday<br>Subject: Example</p></blockquote><p>Current reply</p>",
            "<p>Current reply</p><!-- <hr><p>From: Alex<br>Sent: Monday<br>Subject: Test</p> --><p>Current follow-up</p>"
        ] {
            XCTAssertTrue(try texts(html).contains("Current reply"), html)
            XCTAssertEqual(ReplyQuotePolicy.markOutlookHistoryForRendering(in: html), html)
        }
    }

    func testOrdinaryBlockquoteStillTranslates() throws {
        XCTAssertEqual(try texts("<p>Review this quote:</p><blockquote>A literary quote</blockquote><p>My comments</p>"), ["Review this quote:", "A literary quote", "My comments"])
    }

    func testPlainReplyWithoutBlankLineAndInlineResponse() throws {
        let plain = "New reply\n> Old question\nInline response\n>> Older question"
        let analysis = try analyzePlain(plain)
        XCTAssertEqual(analysis.segments.map(\.sourceText), ["New reply", "Inline response"])
        let result = try EmailInspector.apply(translations: [0: "新回复", 1: "补充回答"], to: analysis)
        XCTAssertTrue(result.splicedHTML.contains("&gt; Old question"))
        XCTAssertTrue(result.splicedHTML.contains("&gt;&gt; Older question"))
        XCTAssertTrue(result.fidelity.nonTextBytesIdentical)
    }

    func testPlainAttributionAndOriginalMessageSeparators() throws {
        for separator in ["On Monday, Alex wrote:", "-----Original Message-----", "-----原始邮件-----"] {
            let analysis = try analyzePlain("Current reply\n\(separator)\nOld body\nOlder body")
            XCTAssertEqual(analysis.segments.map(\.sourceText), ["Current reply"])
        }
    }

    func testHistoryIsUntouchedAndIDsAreDense() throws {
        let html = "<p>First reply</p><blockquote type=\"cite\"><table><tr><td>Old &amp; important</td></tr></table></blockquote><p>Second reply</p>"
        let segments = try SegmentExtractor.extract(from: html)
        XCTAssertEqual(segments.map(\.id), [0, 1])
        let result = HTMLSplicer.splice(html: html, segments: segments, translations: [0: "第一回复", 1: "第二回复"])
        XCTAssertTrue(result.contains("<blockquote type=\"cite\"><table><tr><td>Old &amp; important</td></tr></table></blockquote>"))
        XCTAssertTrue(try HTMLSplicer.verifyFidelity(original: html, spliced: result).nonTextBytesIdentical)
    }

    private func texts(_ html: String) throws -> [String] {
        try SegmentExtractor.extract(from: html).map(\.sourceText)
    }

    private func analyzePlain(_ plain: String) throws -> EmailAnalysis {
        try EmailInspector.analyze(rawMessage: Data("Content-Type: text/plain; charset=utf-8\r\n\r\n\(plain)".utf8))
    }
}
