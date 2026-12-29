import EmailCore
import Foundation
import os
import TranslationCore
import WebKit

/// HTML 渲染副本准备、远程内容拦截规则表（`WKContentRuleList`）与自定义图源（`WKURLSchemeHandler`）。
extension EmailWebView.Coordinator: WKURLSchemeHandler {

    // MARK: - HTML 预处理

    /// 基础渲染副本（引用历史标记 + 纯文本超链接转换 + `cid:` 资源改写）。
    func basePreparedHTML(from sourceHTML: String) -> String {
        if sourceHTML == cachedBaseSourceHTML, let cached = cachedBaseHTML {
            return cached
        }
        let base = CIDReferenceRewriter.rewrite(
            EmailAutolink.linkify(ReplyQuotePolicy.markOutlookHistoryForRendering(in: sourceHTML))
        )
        cachedBaseSourceHTML = sourceHTML
        cachedBaseHTML = base
        return base
    }

    /// 准备要在 WebKit 中渲染的临时 HTML 副本（含响应式排版与默认 24px 阅读边距）。
    func prepareRenderedHTML(from sourceHTML: String) -> String {
        if sourceHTML == cachedPreparedSourceHTML,
           let cached = cachedPreparedHTML {
            return cached
        }

        let base = basePreparedHTML(from: sourceHTML)
        let rendered = EmailResponsiveLayout.injectDefaultReadingMargins(
            into: EmailResponsiveLayout.inject(into: base)
        )
        cachedPreparedSourceHTML = sourceHTML
        cachedPreparedHTML = rendered
        return rendered
    }

    // MARK: - 远程内容策略

    func configureRemoteContentPolicy(_ allows: Bool) {
        guard let webView else { return }
        let controller = webView.configuration.userContentController

        if let existing = Self.blockRuleList {
            controller.remove(existing)
        }
        isBlockingInPlace = false

        guard !allows else { return }

        if let list = Self.blockRuleList {
            controller.add(list)
            isBlockingInPlace = true
        } else {
            Self.compileBlockRuleList { [weak self] list in
                guard let self else { return }
                Self.blockRuleList = list

                guard let list, let webView = self.webView,
                      self.appliedRemotePolicy == false else { return }

                webView.configuration.userContentController.add(list)
                self.isBlockingInPlace = true
                self.loadedRenderedHTML = nil
                self.reloadIfNeeded()
            }
        }
    }

    private static func compileBlockRuleList(completion: @escaping (WKContentRuleList?) -> Void) {
        let json = """
        [{
            "trigger": { "url-filter": "^https?://" },
            "action": { "type": "block" }
        }]
        """

        WKContentRuleListStore.default()?.compileContentRuleList(
            forIdentifier: blockRuleListIdentifier,
            encodedContentRuleList: json
        ) { list, error in
            if let error {
                NSLog("[Mailingo] 远程内容拦截规则编译失败：\(error.localizedDescription)")
            }
            DispatchQueue.main.async { completion(list) }
        }
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        // 译文图源（mailingo-imgout://）：翻译完成后供给渲染好的译文整图；
        // 切回原图的反向过渡期间回退读取同一邮件内的 retainedImageResults。
        if url.scheme == ImageTranslationOverlay.outputScheme {
            guard let cid = ImageTranslationOverlay.contentID(fromOutputURL: url),
                  let translated = presentation?.results[cid] ?? retainedImageResults[cid] else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            Self.imgTrace.notice("图源 cid=\(cid, privacy: .public) → 译文图 \(translated.imageData.count) 字节")
            serve(urlSchemeTask, url: url, mimeType: translated.mimeType, data: translated.imageData)
            return
        }

        guard let cid = CIDReferenceRewriter.contentID(from: url) else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        guard let resource = inlineResources[cid] else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        Self.imgTrace.notice("图源 cid=\(cid, privacy: .public) → 原图 \(resource.data.count) 字节")
        serve(urlSchemeTask, url: url, mimeType: resource.mimeType, data: resource.data)
    }

    private func serve(_ urlSchemeTask: WKURLSchemeTask, url: URL, mimeType: String, data: Data) {
        let response = URLResponse(
            url: url,
            mimeType: mimeType,
            expectedContentLength: data.count,
            textEncodingName: nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
