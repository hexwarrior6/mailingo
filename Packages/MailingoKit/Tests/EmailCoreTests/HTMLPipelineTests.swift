import XCTest

@testable import EmailCore

/// HTML 保真管线 —— 本方案的核心。这些断言就是 `docs/IMPLEMENTATION_PLAN.md`
/// §6「HTML 保真（最高优先级）」那一条的落地。
final class HTMLPipelineTests: XCTestCase {

    // MARK: - 保真：非文本字节必须一个都不变

    /// 最强的那条断言：切片前后，**非文本字节 100% 一致**。
    func testSplicePreservesEveryNonTextByte() throws {
        for fixture in [Fixtures.singlepartHTML, Fixtures.alternativeQP] {
            let analysis = try EmailInspector.analyze(rawMessage: Fixtures.data(fixture))
            let inspection = try EmailInspector.apply(
                translations: markerTranslations(for: analysis),
                to: analysis
            )

            XCTAssertEqual(
                try HTMLTokenizer.skeleton(of: analysis.originalHTML),
                try HTMLTokenizer.skeleton(of: inspection.splicedHTML),
                "[\(fixture)] 非文本字节被改动了"
            )
            XCTAssertEqual(
                try HTMLTokenizer.tagSequence(in: analysis.originalHTML),
                try HTMLTokenizer.tagSequence(in: inspection.splicedHTML),
                "[\(fixture)] 标签序列被改动了"
            )
            XCTAssertGreaterThan(inspection.segments.count, 0, "[\(fixture)] 一个片段都没提取到")
        }
    }

    /// 跑一遍自检 API，确认它自己也是通过的（避免自检逻辑本身是坏的）。
    func testRuntimeFidelityReportIsClean() throws {
        let analysis = try EmailInspector.analyze(rawMessage: Fixtures.data(Fixtures.singlepartHTML))
        let inspection = try EmailInspector.apply(translations: markerTranslations(for: analysis), to: analysis)

        XCTAssertTrue(inspection.fidelity.nonTextBytesIdentical, inspection.fidelity.detail)
        XCTAssertTrue(inspection.fidelity.tagSequenceIdentical, inspection.fidelity.detail)
        XCTAssertEqual(inspection.fidelity.changedSegmentCount, analysis.segments.count)
    }

    /// 译文与原文相同时，结果必须**逐字节**等于原文。
    ///
    /// 这条能成立靠的是 `HTMLSplicer` 对"未改动片段写回原始字节"的处理 ——
    /// 否则 `&#233;` 会被规范化成 `é`，字节就变了。
    func testIdentityTranslationIsByteIdentical() throws {
        let analysis = try EmailInspector.analyze(rawMessage: Fixtures.data(Fixtures.singlepartHTML))
        let identity = Dictionary(uniqueKeysWithValues: analysis.segments.map { ($0.id, $0.sourceText) })
        let spliced = HTMLSplicer.splice(
            html: analysis.originalHTML,
            segments: analysis.segments,
            translations: identity
        )
        XCTAssertEqual(spliced, analysis.originalHTML)
    }

    /// 没有任何文本节点的 HTML，切片必须原样返回（属性测试的定性版本）。
    func testHTMLWithoutTextNodesIsUnchanged() throws {
        let html = #"<table><tr><td><img src="a.png"></td><td></td></tr></table>"#
        let segments = try SegmentExtractor.extract(from: html)
        XCTAssertTrue(segments.isEmpty)
        XCTAssertEqual(HTMLSplicer.splice(html: html, segments: segments, translations: [:]), html)
    }

    // MARK: - 该跳过的必须跳过

    func testScriptAndStyleContentIsNeverExtracted() throws {
        let html = """
        <html><head><style>.a{color:red}</style>
        <script>var greeting = "translate me not";</script></head>
        <body><p>Translate me</p></body></html>
        """
        let texts = try SegmentExtractor.extract(from: html).map(\.sourceText)
        XCTAssertEqual(texts, ["Translate me"])
    }

    func testCommentAndConditionalCommentAreUntouched() throws {
        let html = #"<!--[if mso]><table><tr><td><![endif]--><p>Hello</p><!--[if mso]></td></tr></table><![endif]-->"#
        let analysis = EmailAnalysis(
            decoded: DecodedEmail(),
            originalHTML: html,
            usedPlainTextFallback: false,
            segments: try SegmentExtractor.extract(from: html)
        )
        let spliced = try EmailInspector.apply(translations: markerTranslations(for: analysis), to: analysis).splicedHTML

        XCTAssertTrue(spliced.contains("<!--[if mso]><table><tr><td><![endif]-->"))
        XCTAssertTrue(spliced.contains("<!--[if mso]></td></tr></table><![endif]-->"))
        XCTAssertFalse(spliced.contains("Hello"))
    }

    func testAttributesAreNeverRewritten() throws {
        let html = #"<a href="https://x.test/?a=1&amp;b=2" class="btn" data-id="7" style="color:red">Click</a>"#
        let segments = try SegmentExtractor.extract(from: html)
        let spliced = HTMLSplicer.splice(html: html, segments: segments, translations: [0: "点击"])

        XCTAssertTrue(spliced.contains(#"href="https://x.test/?a=1&amp;b=2""#))
        XCTAssertTrue(spliced.contains(#"data-id="7""#))
        XCTAssertTrue(spliced.contains(#"style="color:red""#))
        XCTAssertTrue(spliced.contains(">点击</a>"))
    }

    func testPlainNumbersAndURLsAreNotTranslated() throws {
        let html = """
        <p>2026</p><p>--</p><p>https://example.com/a?b=1</p><p>user@example.com</p><p>Real text</p>
        """
        XCTAssertEqual(try SegmentExtractor.extract(from: html).map(\.sourceText), ["Real text"])
    }

    /// 裸域名（富链接卡片的标题、手打的域名）不进翻译管线 ——
    /// 它们没有翻译价值，更会污染语言检测的样本（一行 `github.com` 曾把
    /// 整封英文邮件识别成挪威语，报"不支持的语言对：nb → zh"）。
    func testBareDomainsAreNotTranslated() throws {
        let html = """
        <p>github.com</p><p>GitHub.com/Ntngale/messenger</p><p>mail.ntu.edu.sg</p><p>arxiv.org</p><p>Real text</p>
        """
        XCTAssertEqual(try SegmentExtractor.extract(from: html).map(\.sourceText), ["Real text"])
    }

    /// 裸域名的判据必须保守：缩写、版本号、普通短句不能被误伤。
    func testBareDomainFilterDoesNotEatOrdinaryText() throws {
        let html = """
        <p>e.g.</p><p>v1.2.3</p><p>U.S.A</p><p>version 2.0</p><p>Read the docs on GitHub</p>
        """
        XCTAssertEqual(
            try SegmentExtractor.extract(from: html).map(\.sourceText),
            ["e.g.", "v1.2.3", "U.S.A", "version 2.0", "Read the docs on GitHub"]
        )
    }

    // MARK: - 空白与实体

    func testWhitespaceBetweenInlineTagsIsPreserved() throws {
        let html = "<p><b>Hello</b> <i>world</i></p>"
        let segments = try SegmentExtractor.extract(from: html)
        XCTAssertEqual(segments.map(\.sourceText), ["Hello", "world"])

        let spliced = HTMLSplicer.splice(
            html: html,
            segments: segments,
            translations: [0: "你好", 1: "世界"]
        )
        // 两个 <b>/<i> 之间那个空格必须还在
        XCTAssertEqual(spliced, "<p><b>你好</b> <i>世界</i></p>")
    }

    func testEntitiesAreDecodedThenReescaped() throws {
        let html = "<p>Tom &amp; Jerry &lt;3 caf&eacute; &nbsp;end</p>"
        let segments = try SegmentExtractor.extract(from: html)
        XCTAssertEqual(segments.count, 1)
        // 注意 `café` 与 `&nbsp;` 之间那个**普通空格**要保留，
        // 它和 nbsp 是两个不同的空白字符，不能混为一谈。
        XCTAssertEqual(segments[0].sourceText, "Tom & Jerry <3 café \u{00A0}end")

        let spliced = HTMLSplicer.splice(
            html: html,
            segments: segments,
            translations: [0: "汤姆 & 杰瑞 <3 咖啡 \u{00A0}结束"]
        )
        XCTAssertEqual(spliced, "<p>汤姆 &amp; 杰瑞 &lt;3 咖啡 &nbsp;结束</p>")
    }

    func testUnknownEntityIsLeftAlone() throws {
        XCTAssertEqual(HTMLEntities.decode("a &weirdthing; b"), "a &weirdthing; b")
        XCTAssertEqual(HTMLEntities.decode("&#65;&#x42;"), "AB")
    }

    // MARK: - 隐藏 Preheader 与不可见填充字符

    func testHiddenPreheadersAreSkippedWhilePreservingFidelity() throws {
        let padding = String(repeating: "&#8199;&#847; ", count: 60) + String(repeating: "&shy;", count: 60)
        let html = """
        <!DOCTYPE html>
        <html><body>
        <div id="preview_text" style="display:none;font-size:1px;color:#ffffff;line-height:1px;max-height:0px;max-width:0px;opacity:0;overflow:hidden;">Important preview summary\(padding)&nbsp;</div>
        <span id="bsft-preheader" class="preheader" style=" display: none !important; visibility: hidden; opacity: 0; color: transparent; height: 0; max-height: 0; font-size: 0; ">Second hidden preheader&nbsp;\(padding)&zwnj;&nbsp;</span>
        <p>Dear reader,</p>
        <p>This is the real email body.</p>
        </body></html>
        """

        let analysis = EmailAnalysis(
            decoded: DecodedEmail(),
            originalHTML: html,
            usedPlainTextFallback: false,
            segments: try SegmentExtractor.extract(from: html)
        )
        XCTAssertEqual(
            analysis.segments.map(\.sourceText),
            ["Dear reader,", "This is the real email body."],
            "永久隐藏的 preheader 不应进入翻译片段，避免触发 LLM 编号错位与填充符复读"
        )

        let inspection = try EmailInspector.apply(
            translations: [0: "亲爱的读者：", 1: "这是邮件正文。"],
            to: analysis
        )
        XCTAssertTrue(inspection.fidelity.nonTextBytesIdentical, inspection.fidelity.detail)
        XCTAssertTrue(inspection.fidelity.tagSequenceIdentical, inspection.fidelity.detail)
        XCTAssertTrue(inspection.splicedHTML.contains("Important preview summary"))
        XCTAssertTrue(inspection.splicedHTML.contains("亲爱的读者："))
        XCTAssertTrue(inspection.splicedHTML.contains("这是邮件正文。"))
    }

    func testResponsiveDisplayNoneBlocksAreNotSkippedAsPreheaders() throws {
        let html = """
        <html><body>
        <table class="image_block desktop_hide block-1" style="mso-hide: all; display: none; max-height: 0; overflow: hidden;">
            <tr><td><p>Mobile layout headline</p></td></tr>
        </table>
        <div class="hs-hd" style="color: inherit; display:none"><p>Compact mobile caption</p></div>
        <p>Desktop headline</p>
        </body></html>
        """

        let texts = try SegmentExtractor.extract(from: html).map(\.sourceText)
        XCTAssertEqual(texts, ["Mobile layout headline", "Compact mobile caption", "Desktop headline"])
    }

    func testInvisiblePaddingCharactersAreStrippedFromVisibleSegments() throws {
        let padding = String(repeating: "&#8199;&#847; ", count: 30) + String(repeating: "&shy;", count: 20) + "&zwnj;\u{200B}\u{FEFF}"
        let html = """
        <html><body>
        <p>Hello world\(padding)</p>
        <p>\(padding)</p>
        <p>Family 👨‍👩‍👧‍👦 &nbsp;day</p>
        </body></html>
        """

        let texts = try SegmentExtractor.extract(from: html).map(\.sourceText)
        XCTAssertEqual(texts, ["Hello world", "Family 👨‍👩‍👧‍👦 \u{00A0}day"])
    }

    /// 回归：营销邮件常在隐藏 preheader 的开标签 `>` 后紧跟 U+034F（Combining Grapheme Joiner）。
    /// Swift 的 Character 会把 `>` 和 `\u{034F}` 合并成单个字素簇；若按 Character 找 `>`，
    /// 会跳过开标签的 `>`、吞掉 `</div>`，导致整个正文被错算在隐藏 preheader 栈内而 0 段可译。
    func testHiddenPreheaderStartingWithCombiningGraphemeJoinerDoesNotSwallowBody() throws {
        let cgjPad = String(repeating: "\u{034F} \u{200C} \u{00A0} \u{2007} \u{FEFF} ", count: 40)
        let html = """
        <!DOCTYPE html>
        <html><body>
        <div style="display:none !important;visibility:hidden;font-size:1px;opacity:0;max-height:0px;overflow:hidden;">Hidden summary</div>
        <div style="display:none !important;visibility:hidden;font-size:1px;opacity:0;max-height:0px;overflow:hidden;">\(cgjPad)</div>
        <table><tr><td>Hi reader,</td></tr><tr><td>Get 30% off your first year.</td></tr></table>
        <!-- comment -->\u{034F}<p>\u{034F}Offer expires soon.</p>
        </body></html>
        """

        let analysis = EmailAnalysis(
            decoded: DecodedEmail(),
            originalHTML: html,
            usedPlainTextFallback: false,
            segments: try SegmentExtractor.extract(from: html)
        )
        XCTAssertEqual(
            analysis.segments.map(\.sourceText),
            ["Hi reader,", "Get 30% off your first year.", "Offer expires soon."]
        )

        let inspection = try EmailInspector.apply(
            translations: [0: "你好，读者：", 1: "首年享 7 折优惠。", 2: "优惠即将到期。"],
            to: analysis
        )
        XCTAssertTrue(inspection.fidelity.nonTextBytesIdentical, inspection.fidelity.detail)
        XCTAssertTrue(inspection.fidelity.tagSequenceIdentical, inspection.fidelity.detail)
        XCTAssertTrue(inspection.splicedHTML.contains("首年享 7 折优惠。"))
        XCTAssertTrue(inspection.splicedHTML.contains("优惠即将到期。"))
    }

    /// 未闭合的 `<` 不能把后面的正文整段吃掉。
    func testUnclosedAngleBracketDoesNotSwallowTheRest() throws {
        let html = "<p>a < b</p><p>second</p>"
        let texts = try SegmentExtractor.extract(from: html).map(\.sourceText)
        XCTAssertTrue(texts.contains("second"), "第二个段落被吞掉了：\(texts)")
    }

    /// 把 App 右侧预览窗格的内容钉住：标记确实插进去了，
    /// 而**非文本**东西确实还在。
    ///
    /// 这个 fixture 没有图片。图片相关的断言放在下一个用例中。
    func testMarkerSplicedSinglepartFixtureKeepsStructureAndInsertsMarkers() throws {
        let analysis = try EmailInspector.analyze(rawMessage: Fixtures.data(Fixtures.singlepartHTML))
        let inspection = try EmailInspector.apply(translations: markerTranslations(for: analysis), to: analysis)

        XCTAssertFalse(inspection.usedPlainTextFallback)
        XCTAssertGreaterThan(inspection.segments.count, 0)

        // 标记出现在结果里
        XCTAssertTrue(inspection.splicedHTML.contains("〖0〗"))
        // 结构性的东西一个都没丢
        XCTAssertTrue(inspection.splicedHTML.contains("href="))
        XCTAssertTrue(inspection.splicedHTML.contains("<table"))
        XCTAssertTrue(inspection.splicedHTML.contains("<style>"))
        // 原文里的 URL 没被当成文本翻译掉
        for segment in analysis.segments {
            XCTAssertFalse(segment.sourceText.hasPrefix("http"), "URL 被送去翻译了：\(segment.sourceText)")
        }
    }

    /// 带图片、条件注释和按钮的营销邮件：切片后这些必须原样都在。
    func testMarkerSplicedMarketingFixtureKeepsImagesAndConditionalComments() throws {
        let analysis = try EmailInspector.analyze(rawMessage: Fixtures.data(Fixtures.alternativeQP))
        let inspection = try EmailInspector.apply(translations: markerTranslations(for: analysis), to: analysis)

        XCTAssertTrue(inspection.splicedHTML.contains("<img"))
        XCTAssertTrue(inspection.splicedHTML.contains("<!--[if mso]>"))
        XCTAssertTrue(inspection.splicedHTML.contains("class=\"btn\""))
        XCTAssertTrue(inspection.splicedHTML.contains("utm_source=email&amp;utm_medium=digest"))
        // 追踪像素的 src 也不能被动
        XCTAssertTrue(inspection.splicedHTML.contains("track.example.com/open.gif"))
    }

    // MARK: - 附件图片在末尾展示（对齐 Apple Mail 行为）

    func testAttachedImageIsAppendedAtEndOfHTML() throws {
        let raw = Data("""
        Content-Type: multipart/mixed; boundary="bound-mix"\r
        \r
        --bound-mix\r
        Content-Type: text/html; charset="utf-8"\r
        \r
        <html><body><p>Hello world</p></body></html>\r
        --bound-mix\r
        Content-Type: image/jpeg; name="poster.jpg"\r
        Content-Disposition: attachment; filename="poster.jpg"\r
        Content-Transfer-Encoding: base64\r
        \r
        /9j/4AAQSkZJRg==\r
        --bound-mix--\r
        """.utf8)

        let analysis = try EmailInspector.analyze(rawMessage: raw)
        XCTAssertTrue(analysis.originalHTML.contains("class=\"mailingo-attachments\""))
        XCTAssertTrue(analysis.originalHTML.contains("src=\"cid:attachment-1@mailingo\""))
        XCTAssertTrue(analysis.originalHTML.contains("alt=\"poster.jpg\""))

        // 切片及保真验证也应 100% 通过
        let inspection = try EmailInspector.apply(translations: markerTranslations(for: analysis), to: analysis)
        XCTAssertTrue(inspection.fidelity.nonTextBytesIdentical)
        XCTAssertTrue(inspection.fidelity.tagSequenceIdentical)
        XCTAssertTrue(inspection.splicedHTML.contains("src=\"cid:attachment-1@mailingo\""))
    }

    func testAlreadyReferencedInlineImageIsNotDuplicatedAtEnd() throws {
        let raw = Data("""
        Content-Type: multipart/related; boundary="bound-rel"\r
        \r
        --bound-rel\r
        Content-Type: text/html; charset="utf-8"\r
        \r
        <html><body><p>Logo here: <img src="cid:my-logo@ntu"></p></body></html>\r
        --bound-rel\r
        Content-Type: image/png\r
        Content-ID: <my-logo@ntu>\r
        Content-Transfer-Encoding: base64\r
        \r
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=\r
        --bound-rel--\r
        """.utf8)

        let analysis = try EmailInspector.analyze(rawMessage: raw)
        XCTAssertFalse(analysis.originalHTML.contains("class=\"mailingo-attachments\""), "已在正文中引用的内联图不应在末尾重复出现")
    }

    // MARK: - 辅助

    // MARK: - 保真自检的"只分词一趟"优化

    /// 从已有分词结果拼出来的骨架，必须和重新分词得到的**完全一致**。
    ///
    /// 保真自检原先对每份 HTML 分三趟（skeleton 内部一趟、直接又一趟，
    /// 外加 tagSequence），一封 287 KB 的邮件因此白烧约 0.8 秒。
    /// 现在改成每份只分一趟、骨架和文本都从这一趟里出 ——
    /// 这个用例就是钉住"优化没有改变结果"。
    func testSkeletonFromRunsMatchesSkeletonOfHTML() throws {
        for fixture in [Fixtures.singlepartHTML, Fixtures.alternativeQP] {
            let html = try EmailInspector
                .analyze(rawMessage: Fixtures.data(fixture))
                .originalHTML

            XCTAssertEqual(
                HTMLTokenizer.skeleton(from: try HTMLTokenizer.textRuns(in: html), in: html),
                try HTMLTokenizer.skeleton(of: html),
                "[\(fixture)] 复用分词结果拼出的骨架与重新分词不一致"
            )
        }
    }

    private func markerTranslations(for analysis: EmailAnalysis) -> [Int: String] {
        Dictionary(uniqueKeysWithValues: analysis.segments.map { ($0.id, "〖\($0.id)〗") })
    }
}
