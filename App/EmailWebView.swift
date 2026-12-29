import SwiftUI
import WebKit
import os

import EmailCore
import TranslationCore

/// 渲染一封邮件的 HTML。
///
/// 这是"像邮件客户端一样自己渲染"的那一层。它负责三件 WKWebView 默认做不了的事：
///
/// 1. **内嵌图片（`cid:`）** —— HTML 里写的是 `src="cid:logo@example"`，
///    WebKit 不知道 `cid:` 是什么协议，图会完全显示不出来。
///    这里先把 `cid:` 改写成自定义 scheme，再由 `WKURLSchemeHandler` 喂字节。
/// 2. **外部内容默认阻断** —— 远程图片是最常见的追踪手段
///    （发件人靠它知道你什么时候、看了几次）。和 Mail 一样默认不加载，
///    用户点了「载入远程图片」才放行。用 `WKContentRuleList` 在 WebKit 层拦，
///    而不是靠改写 HTML —— 这样 CSS 背景、字体、追踪像素也一并挡住。
/// 3. **链接跳浏览器** —— 邮件里的链接绝不能在这个小窗格里导航走。
///
/// 另外 `allowsContentJavaScript = false`：邮件里的脚本一律不执行。
/// 有了这一条就不需要再去 HTML 里"剥离 `<script>`"了 —— 那是重复的防线。
struct EmailWebView: NSViewRepresentable {

    /// 图片翻译的呈现层：每张内联图的角标状态、已翻译的图源、点击回调。
    ///
    /// 原文窗格传 nil —— 角标只出现在译文一侧。
    struct ImageTranslationPresentation {
        /// Content-ID → 角标形态（决定按钮文案：译 / … / 原）。
        var badges: [String: ImageTranslationOverlay.Badge]
        /// Content-ID → 渲染好的译文图（scheme handler 用它替换原图字节）。
        var results: [String: TranslatedImage]
        /// 用户点了角标：参数是 Content-ID。
        var onAction: (String) -> Void
    }

    let html: String
    /// MIME 里解出来的内嵌资源（`Content-ID` → 字节）。
    let inlineResources: [String: InlineResource]
    /// 是否允许加载外部（http/https）内容。
    let allowsRemoteContent: Bool
    /// 随正文一起滚动的 Apple Mail 风格邮件头（通过 Shadow DOM 注入到 WebView 顶部）。
    var headerPayload: MailHeaderInjector.Payload?
    /// 图片翻译呈现层（nil = 不显示任何角标）。
    var imageTranslation: ImageTranslationPresentation?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            inlineResources: inlineResources,
            presentation: imageTranslation,
            headerPayload: headerPayload
        )
    }

    private static let domReadyMessageName = "mailingoDomReady"

    private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?

        init(target: Coordinator) {
            self.target = target
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    static func makeConfiguredWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 邮件里的脚本一律不执行。这一条就是脚本防护，不需要再手动剥 <script>。
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(coordinator, forURLScheme: CIDReferenceRewriter.scheme)
        // 译文图的图源 scheme —— 与原图不同 URL，避免 WebKit 缓存返回旧图
        configuration.setURLSchemeHandler(coordinator, forURLScheme: ImageTranslationOverlay.outputScheme)
        // DOM 就绪回执：在 .defaultClient 世界运行（与 MailHeaderInjector / ReplyQuoteCollapser 同世界），
        // 即使 allowsContentJavaScript = false 也能在 DOM 解析完成时立刻通知宿主显影，不被慢远程图片卡住。
        let messageProxy = WeakScriptMessageHandler(target: coordinator)
        configuration.userContentController.add(
            messageProxy,
            contentWorld: .defaultClient,
            name: domReadyMessageName
        )
        // 图片翻译浮标点击回执（同样在 .defaultClient 世界，无需邮件 JS 或改写 HTML <a>）。
        configuration.userContentController.add(
            messageProxy,
            contentWorld: .defaultClient,
            name: ImageTranslationBadgeInjector.actionMessageName
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.wantsLayer = true

        coordinator.attach(webView)
        return webView
    }

    func makeNSView(context: Context) -> WKWebView {
        Self.makeConfiguredWebView(coordinator: context.coordinator)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.update(
            html: html,
            inlineResources: inlineResources,
            allowsRemoteContent: allowsRemoteContent,
            headerPayload: headerPayload,
            presentation: imageTranslation
        )
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler, WKScriptMessageHandler {

        private static let imgTrace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "img")
        private static let loadTrace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "webview")

        /// 连接阶段就设成 nil，让 `scheme` 与 `LocalizedError` 的说法保持一致
        private static let blockRuleListIdentifier = "com.zhuyuhao.Mailingo.block-remote-content"
        /// 远程内容拦截规则。编译一次后复用。
        private static var blockRuleList: WKContentRuleList?
        /// 兜底显影时限：正常 DOM 就绪只需 ~20ms；即使脚本消息意外未达，也绝不让页面白屏卡住。
        private static let revealFallbackDelay: TimeInterval = 0.45

        private var inlineResources: [String: InlineResource]
        /// 图片翻译的呈现层：角标决定按钮文案，results 决定 cid 取哪份图源。
        private var presentation: ImageTranslationPresentation?
        /// 当前邮件内已见过的译文图缓存，确保点击「看原图」触发反向扫光动画期间
        /// `mailingo-imgout://` 仍可由 scheme handler 稳定供图，不出现闪断。
        private var retainedImageResults: [String: TranslatedImage] = [:]
        private var lastImageBadgePayload: ImageTranslationBadgeInjector.Payload?
        private var headerPayload: MailHeaderInjector.Payload?
        private var lastHeaderPayload: MailHeaderInjector.Payload?
        private var shouldFadeInOnReveal = false
        private var loadGeneration = 0
        private var revealedGeneration = 0
        private var loadStartedAt: Date?
        private var revealFallbackWork: DispatchWorkItem?
        private weak var webView: WKWebView?

        private var currentHTML = ""
        /// 上一次渲染的**源 HTML** —— 用于区分「同一封邮件的增量重载」和「换了新邮件」
        private var lastSourceHTML = ""
        private var loadedRenderedHTML: String?

        // 缓存：对同一份 sourceHTML，完整渲染副本不依赖图片翻译角标（角标改为 Shadow DOM 悬浮层），
        // 长邮件直接复用，切换图片翻译状态时完全不再重载 HTML。
        private var cachedBaseSourceHTML: String?
        private var cachedBaseHTML: String?
        private var cachedPreparedSourceHTML: String?
        private var cachedPreparedHTML: String?

        /// 同一封邮件内的增量重载（角标/图源变化）要**恢复滚动位置**：
        /// loadHTMLString 会把页面顶回最上面，用户正读着内容会被拽走。
        /// 横向也要存 —— 宽表格/海报图的横向滚动位置一样会丢。
        private var pendingScroll: CGPoint?
        private var expandedQuoteIDs: [String] = []
        /// 恢复的定时重申 —— didFinish 时布局往往还没定型（图片解码、远程图
        /// 重新加载），只恢复一次会被后续布局变化漂走；分几个时间点反复钉回。
        /// 用户一旦开始滚动（滚轮/触控板事件），立刻停止钉位——
        /// 钉位是帮用户稳住页面，不是和他抢滚动条。
        private var scrollRestoreWork: [DispatchWorkItem] = []
        private var scrollEventMonitor: Any?
        private var userScrolledDuringRestore = false
        private var appliedRemotePolicy: Bool?
        /// 拦截规则是否**已经真正挂到 controller 上**（注意：不是"编译好了"）。
        private var isBlockingInPlace = false

        init(
            inlineResources: [String: InlineResource],
            presentation: ImageTranslationPresentation?,
            headerPayload: MailHeaderInjector.Payload?
        ) {
            self.inlineResources = inlineResources
            self.presentation = presentation
            self.headerPayload = headerPayload
        }

        deinit {
            // 恢复窗口期的滚轮监听随协调器一起摘除
            revealFallbackWork?.cancel()
            stopUserScrollMonitor()
        }

        func attach(_ webView: WKWebView) {
            self.webView = webView
        }

        func update(
            html: String,
            inlineResources: [String: InlineResource],
            allowsRemoteContent: Bool,
            headerPayload: MailHeaderInjector.Payload?,
            presentation: ImageTranslationPresentation?
        ) {
            self.currentHTML = html
            self.inlineResources = inlineResources
            self.presentation = presentation
            if let results = presentation?.results {
                for (key, value) in results {
                    retainedImageResults[key] = value
                }
            }
            self.headerPayload = headerPayload

            if appliedRemotePolicy != allowsRemoteContent {
                appliedRemotePolicy = allowsRemoteContent
                configureRemoteContentPolicy(allowsRemoteContent)
                // 策略变化必须重新加载才会对已发出的请求生效
                loadedRenderedHTML = nil
            }

            reloadIfNeeded()

            // 若仅邮件头变化（如补翻标题完成、翻译状态转圈切换），原地更新不重载页面。
            // 必须与 WKUserScript 处于同一个 `.defaultClient` 内容世界，否则拿不到
            // 挂在宿主/window 上的渲染函数（expando 属性不跨 ContentWorld 共享）。
            if let headerPayload, headerPayload != lastHeaderPayload, loadedRenderedHTML != nil {
                lastHeaderPayload = headerPayload
                webView?.evaluateJavaScript(
                    MailHeaderInjector.updateScript(payload: headerPayload),
                    in: nil,
                    in: .defaultClient,
                    completionHandler: nil
                )
            }

            // 图片翻译状态变化（悬停点击 → 翻译中 → 已翻译原位换图 → 看原图）全部走 Shadow DOM 原位更新，
            // 绝不重载整页 HTML，滚动位置天然不动、动画丝滑连贯。
            if loadedRenderedHTML != nil {
                let nextBadgePayload = presentation.map { ImageTranslationBadgeInjector.Payload.make(from: $0.badges) }
                if nextBadgePayload != lastImageBadgePayload {
                    lastImageBadgePayload = nextBadgePayload
                    let js = nextBadgePayload.map { ImageTranslationBadgeInjector.updateScript(payload: $0) }
                        ?? ImageTranslationBadgeInjector.removeScript
                    webView?.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
                }
            }
        }

        // MARK: 加载

        private func reloadIfNeeded() {
            guard let webView else { return }

            // ★ 要拦截、但规则还没挂上 —— **先别加载**。
            //
            // 规则表的编译是异步的。早先这里没等它，于是首次渲染会在
            // 规则就位之前把 HTML 加载出去：那几毫秒里远程图片的请求**已经发出去了**，
            // 发件人该知道的已经知道了。"拦截"却没拦住，等于白做。
            // 宁可多等一个异步回合，也不能先放请求出去。
            if appliedRemotePolicy == false, !isBlockingInPlace { return }

            // 若源 HTML 未发生变化且已有加载好的渲染副本，无需重新推导或重新加载
            if currentHTML == lastSourceHTML,
               loadedRenderedHTML != nil {
                return
            }
            if currentHTML != lastSourceHTML {
                retainedImageResults = presentation?.results ?? [:]
            }

            let rendered = prepareRenderedHTML(from: currentHTML)
            guard loadedRenderedHTML != rendered else { return }

            // 同一封邮件（源 HTML 未变）的增量重载（如切换远程图片策略）→ 记住滚动位置，加载完恢复；
            // 换了新邮件 → 正常从顶部开始。
            // 读滚动位置用 evaluateJavaScript（页面 JS 禁用时它依然可用，公开 API）
            let sameEmail = (currentHTML == lastSourceHTML)
            lastSourceHTML = currentHTML

            if sameEmail {
                webView.evaluateJavaScript(
                    "[window.scrollX, window.scrollY, " + ReplyQuoteCollapser.expandedStateScript + "]",
                    in: nil,
                    in: .defaultClient
                ) { [weak self] result in
                    var point = CGPoint.zero
                    if case .success(let value) = result,
                       let array = value as? [Any], array.count == 3,
                       let x = array[0] as? Double, let y = array[1] as? Double {
                        point = CGPoint(x: x, y: y)
                        self?.expandedQuoteIDs = array[2] as? [String] ?? []
                    }
                    DispatchQueue.main.async {
                        self?.loadRendered(rendered, scrollTo: point)
                    }
                }
            } else {
                expandedQuoteIDs = []
                loadRendered(rendered, scrollTo: nil)
            }
        }

        /// 基础渲染副本（纯文本超链接转换 + cid: 资源改写）。
        /// 这一步在长邮件上（例如数百 KB 的 Newsletter）耗时较大，只要源 HTML 未变就坚决复用。
        private func basePreparedHTML(from sourceHTML: String) -> String {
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

        /// 准备要在 WebKit 中渲染的临时 HTML 副本。
        /// 纯文本链接自动包装为超链接、重写 cid: 资源、注入响应式排版样式。
        /// 图片翻译浮标改由 Shadow DOM 独立挂载，不再改写邮件内的 `<img>` / `<a>` DOM。
        private func prepareRenderedHTML(from sourceHTML: String) -> String {
            if sourceHTML == cachedPreparedSourceHTML,
               let cached = cachedPreparedHTML {
                return cached
            }

            let base = basePreparedHTML(from: sourceHTML)
            let rendered = Self.injectDefaultReadingMargins(
                into: EmailResponsiveLayout.inject(into: base)
            )
            cachedPreparedSourceHTML = sourceHTML
            cachedPreparedHTML = rendered
            return rendered
        }

        /// 为未自行声明 `body` 边距的普通邮件提供与邮件头对齐的 24px 左右留白
        ///（无 `!important` 且插在 `<head>` 最前，营销/票据邮件自带的 `margin: 0` 会自然覆盖）。
        private static func injectDefaultReadingMargins(into html: String) -> String {
            let marker = "id=\"mailingo-reading-margin\""
            guard !html.contains(marker) else { return html }
            let styleTag = "<style \(marker)>body { margin: 18px 24px 24px; }</style>"

            if let headOpen = html.range(of: #"<head\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
                var out = html
                out.insert(contentsOf: styleTag, at: headOpen.upperBound)
                return out
            }
            if let htmlOpen = html.range(of: #"<html\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
                var out = html
                out.insert(contentsOf: "<head>\(styleTag)</head>", at: htmlOpen.upperBound)
                return out
            }
            if let doctype = html.range(of: #"<!doctype\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
                var out = html
                out.insert(contentsOf: styleTag, at: doctype.upperBound)
                return out
            }
            return styleTag + html
        }

        /// 执行一次渲染副本加载。加载时**重新推导**注入结果 ——
        /// 等待读滚动位置期间状态可能又变了，永远加载最新的一版。
        private func loadRendered(_ rendered: String, scrollTo point: CGPoint?) {
            guard let webView else { return }
            let renderedToLoad = prepareRenderedHTML(from: currentHTML)
            pendingScroll = point
            loadedRenderedHTML = renderedToLoad
            loadGeneration += 1
            let generation = loadGeneration
            loadStartedAt = Date()
            revealFallbackWork?.cancel()
            revealFallbackWork = nil

            // App-owned scripts run even with email JavaScript disabled. Install
            // at document end so header/folding/reveal do not wait for slow or
            // hanging remote images (e.g. read-duration tracking pixels).
            let controller = webView.configuration.userContentController
            controller.removeAllUserScripts()
            if let headerPayload {
                lastHeaderPayload = headerPayload
                controller.addUserScript(WKUserScript(
                    source: MailHeaderInjector.script(payload: headerPayload),
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: .defaultClient
                ))
            }
            controller.addUserScript(WKUserScript(
                source: ReplyQuoteCollapser.script(expandedIDs: expandedQuoteIDs),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            ))
            if let badgePayload = presentation.map({ ImageTranslationBadgeInjector.Payload.make(from: $0.badges) }) {
                lastImageBadgePayload = badgePayload
                controller.addUserScript(WKUserScript(
                    source: ImageTranslationBadgeInjector.script(payload: badgePayload),
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: .defaultClient
                ))
            } else {
                lastImageBadgePayload = nil
            }
            controller.addUserScript(WKUserScript(
                source: """
                (() => {
                    try {
                        window.webkit.messageHandlers.\(EmailWebView.domReadyMessageName).postMessage(\(generation));
                    } catch (e) {}
                })();
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            ))
            shouldFadeInOnReveal = (point == nil)
            if shouldFadeInOnReveal {
                webView.alphaValue = 0
            }
            if webView.alphaValue < 1 {
                let fallback = DispatchWorkItem { [weak self] in
                    self?.revealIfNeeded(generation: generation, reason: "fallback-timeout")
                }
                revealFallbackWork = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealFallbackDelay, execute: fallback)
            }
            Self.loadTrace.notice(
                "loadRendered gen=\(generation) html=\(renderedToLoad.count)B remote=\(self.appliedRemotePolicy ?? false) fadeIn=\(self.shouldFadeInOnReveal)"
            )
            webView.loadHTMLString(renderedToLoad, baseURL: nil)
        }

        // MARK: WKScriptMessageHandler —— DOM 就绪立即显影

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            if message.name == ImageTranslationBadgeInjector.actionMessageName {
                if let key = message.body as? String, !key.isEmpty {
                    presentation?.onAction(key)
                }
                return
            }
            guard message.name == EmailWebView.domReadyMessageName else { return }
            let generation: Int
            if let intValue = message.body as? Int {
                generation = intValue
            } else if let number = message.body as? NSNumber {
                generation = number.intValue
            } else {
                return
            }
            guard generation == loadGeneration else { return }
            applyScrollRestore()
            revealIfNeeded(generation: generation, reason: "dom-ready")
        }

        private func revealIfNeeded(generation: Int, reason: String) {
            guard generation == loadGeneration, revealedGeneration != generation, let webView else { return }
            revealedGeneration = generation
            revealFallbackWork?.cancel()
            revealFallbackWork = nil

            let fadeIn = shouldFadeInOnReveal
            shouldFadeInOnReveal = false
            let elapsedMs = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
            Self.loadTrace.notice("reveal gen=\(generation) reason=\(reason, privacy: .public) elapsed=\(elapsedMs)ms")

            if fadeIn {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.20
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    webView.animator().alphaValue = 1
                }
            } else if webView.alphaValue < 1 {
                webView.alphaValue = 1
            }
        }

        // MARK: 远程内容策略

        private func configureRemoteContentPolicy(_ allows: Bool) {
            guard let webView else { return }
            let controller = webView.configuration.userContentController

            // 先把可能存在的旧规则摘掉，避免叠加
            if let existing = Self.blockRuleList {
                controller.remove(existing)
            }
            isBlockingInPlace = false

            // 放行：摘掉规则就行
            guard !allows else { return }

            if let list = Self.blockRuleList {
                // 已经编译过，直接挂上
                controller.add(list)
                isBlockingInPlace = true
            } else {
                Self.compileBlockRuleList { [weak self] list in
                    guard let self else { return }
                    Self.blockRuleList = list

                    // 编译期间策略可能又被切走了，要重新确认
                    guard let list, let webView = self.webView,
                          self.appliedRemotePolicy == false else { return }

                    webView.configuration.userContentController.add(list)
                    self.isBlockingInPlace = true
                    self.loadedRenderedHTML = nil
                    // 规则就位了，这次才真的加载
                    self.reloadIfNeeded()
                }
            }
        }

        private static func compileBlockRuleList(completion: @escaping (WKContentRuleList?) -> Void) {
            // 拦掉所有 http/https 子资源。自定义 scheme 不受影响
            // （`url-filter` 只匹配 http/https 开头）。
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

        // MARK: WKURLSchemeHandler —— 把 cid: 变成真实图片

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
                // 找不到对应部件：安静失败即可，不要弹错（邮件里常有无主的 cid 引用）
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

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
            // 没有需要清理的异步工作
        }

        // MARK: WKUIDelegate —— 处理 target="_blank" 或新窗口链接

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        // MARK: WKNavigationDelegate

        /// 全部子资源（含远程图片）加载完毕后的收尾：重新校准邮件头留白、引用折叠与滚动位置。
        /// 显影本身已在 DOM 就绪时完成，不再等慢/挂起的外部追踪像素。
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let generation = loadGeneration
            let elapsedMs = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
            Self.loadTrace.notice("didFinish gen=\(generation) elapsed=\(elapsedMs)ms")

            let runCollapse = { [weak self] in
                guard let self else { return }
                // 必须与 WKUserScript 处于同一个 `.defaultClient` 内容世界。
                webView.evaluateJavaScript(
                    ReplyQuoteCollapser.script(expandedIDs: self.expandedQuoteIDs),
                    in: nil,
                    in: .defaultClient
                ) { [weak self] result in
                    if case .failure(let error) = result {
                        NSLog("[Mailingo] 引用折叠失败：%@", error.localizedDescription)
                    }
                    self?.applyScrollRestore()
                    self?.scheduleScrollRestoration()
                    if let badgePayload = self?.presentation.map({ ImageTranslationBadgeInjector.Payload.make(from: $0.badges) }) {
                        self?.lastImageBadgePayload = badgePayload
                        webView.evaluateJavaScript(
                            ImageTranslationBadgeInjector.updateScript(payload: badgePayload),
                            in: nil,
                            in: .defaultClient,
                            completionHandler: nil
                        )
                    }
                    self?.revealIfNeeded(generation: generation, reason: "didFinish")
                }
            }
            if let headerPayload {
                webView.evaluateJavaScript(
                    MailHeaderInjector.script(payload: headerPayload),
                    in: nil,
                    in: .defaultClient
                ) { _ in
                    runCollapse()
                }
            } else {
                runCollapse()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleNavigationFailure(error, stage: "didFail")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleNavigationFailure(error, stage: "didFailProvisional")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Self.loadTrace.error("WebContent process terminated gen=\(self.loadGeneration) → reload")
            loadedRenderedHTML = nil
            revealIfNeeded(generation: loadGeneration, reason: "process-terminated")
            reloadIfNeeded()
        }

        private func handleNavigationFailure(_ error: Error, stage: String) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                Self.loadTrace.debug("\(stage, privacy: .public) cancelled gen=\(self.loadGeneration)")
                return
            }
            Self.loadTrace.error("\(stage, privacy: .public) failed gen=\(self.loadGeneration): \(error.localizedDescription, privacy: .public)")
            revealIfNeeded(generation: loadGeneration, reason: stage)
        }


        /// 布局随图片解码/远程图加载仍在变化 —— 分几个时间点反复钉回，
        /// 直到布局稳定**或用户开始滚动**（监听到第一个滚轮事件就收手，
        /// 钉位是帮用户稳住页面，不是和他抢滚动条）。新调度取消旧定时器。
        private func scheduleScrollRestoration() {
            scrollRestoreWork.forEach { $0.cancel() }
            scrollRestoreWork = []
            userScrolledDuringRestore = false
            startUserScrollMonitor()

            scrollRestoreWork = [0.1, 0.3, 0.6, 1.0].map { delay in
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    defer { if delay >= 1.0 { self.stopUserScrollMonitor() } }
                    guard !userScrolledDuringRestore else { return }
                    applyScrollRestore()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                return work
            }
        }

        private func applyScrollRestore() {
            guard let point = pendingScroll else { return }
            webView?.evaluateJavaScript(
                "window.scrollTo(\(point.x), \(point.y))",
                completionHandler: nil
            )
        }

        // MARK: 用户滚动监听

        private func startUserScrollMonitor() {
            guard scrollEventMonitor == nil else { return }
            userScrolledDuringRestore = false
            scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.userScrolledDuringRestore = true
                self?.stopUserScrollMonitor()
                return event
            }
        }

        private func stopUserScrollMonitor() {
            if let monitor = scrollEventMonitor {
                NSEvent.removeMonitor(monitor)
                scrollEventMonitor = nil
            }
        }

        /// 邮件里的链接一律交给默认浏览器打开，绝不在这个小窗格里导航走。
        /// 图片翻译的角标（`mailingo-imgtrans://`）是唯一的例外 ——
        /// 它不是链接，是按钮：拦下来交给上层触发翻译/切回。
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // 首次加载（loadHTMLString）没有 navigationType .linkActivated
            if (navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil),
               let url = navigationAction.request.url {
                if url.scheme == ImageTranslationOverlay.scheme {
                    decisionHandler(.cancel)
                    if let cid = ImageTranslationOverlay.actionID(from: url) {
                        presentation?.onAction(cid)
                    }
                    return
                }
                if url.scheme == CIDReferenceRewriter.scheme {
                    decisionHandler(.allow)
                } else {
                    NSWorkspace.shared.open(url)
                    decisionHandler(.cancel)
                }
                return
            }
            decisionHandler(.allow)
        }
    }
}
