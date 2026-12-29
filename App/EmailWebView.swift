import SwiftUI
import WebKit
import os

import EmailCore
import TranslationCore

/// 渲染一封邮件的 HTML。
///
/// 它负责三件 WKWebView 默认做不了的事：
/// 1. **内嵌图片（`cid:`）与译文图源（`mailingo-imgout:`）** —— 见 `EmailWebView+Resources.swift`；
/// 2. **外部内容默认阻断** —— 用 `WKContentRuleList` 在 WebKit 层拦截 http/https 子资源；
/// 3. **链接跳浏览器与 DOM 就绪立即显影** —— 见 `EmailWebView+Navigation.swift`。
///
/// 另外 `allowsContentJavaScript = false`：邮件里的脚本一律不执行；
/// 宿主脚本（邮件头、引用折叠、图片翻译浮标、DOM 就绪回执）运行在 `.defaultClient` 内容世界。
struct EmailWebView: NSViewRepresentable {

    /// 图片翻译的呈现层：每张内联/远程图的角标状态、已翻译的图源、点击回调。
    /// 原文窗格传 nil —— 浮标只出现在译文一侧。
    struct ImageTranslationPresentation {
        var badges: [String: ImageTranslationOverlay.Badge]
        var results: [String: TranslatedImage]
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

    static let domReadyMessageName = "mailingoDomReady"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            inlineResources: inlineResources,
            presentation: imageTranslation,
            headerPayload: headerPayload
        )
    }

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
        configuration.setURLSchemeHandler(coordinator, forURLScheme: ImageTranslationOverlay.outputScheme)

        let messageProxy = WeakScriptMessageHandler(target: coordinator)
        configuration.userContentController.add(
            messageProxy,
            contentWorld: .defaultClient,
            name: domReadyMessageName
        )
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

    final class Coordinator: NSObject {

        static let imgTrace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "img")
        static let loadTrace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "webview")

        static let blockRuleListIdentifier = "com.zhuyuhao.Mailingo.block-remote-content"
        static var blockRuleList: WKContentRuleList?
        /// 兜底显影时限：正常 DOM 就绪只需 ~20ms；即使脚本消息意外未达，也绝不让页面白屏卡住。
        static let revealFallbackDelay: TimeInterval = 0.45

        var inlineResources: [String: InlineResource]
        var presentation: ImageTranslationPresentation?
        /// 当前邮件内已见过的译文图缓存，确保点击「看原图」触发反向扫光动画期间
        /// `mailingo-imgout://` 仍可由 scheme handler 稳定供图，不出现闪断。
        var retainedImageResults: [String: TranslatedImage] = [:]
        var lastImageBadgePayload: ImageTranslationBadgeInjector.Payload?
        var headerPayload: MailHeaderInjector.Payload?
        var lastHeaderPayload: MailHeaderInjector.Payload?
        var shouldFadeInOnReveal = false
        var loadGeneration = 0
        var revealedGeneration = 0
        var loadStartedAt: Date?
        var revealFallbackWork: DispatchWorkItem?
        weak var webView: WKWebView?

        var currentHTML = ""
        /// 上一次渲染的**源 HTML** —— 用于区分「同一封邮件的增量重载」和「换了新邮件」
        var lastSourceHTML = ""
        var loadedRenderedHTML: String?

        var cachedBaseSourceHTML: String?
        var cachedBaseHTML: String?
        var cachedPreparedSourceHTML: String?
        var cachedPreparedHTML: String?

        var pendingScroll: CGPoint?
        var expandedQuoteIDs: [String] = []
        var scrollRestoreWork: [DispatchWorkItem] = []
        var scrollEventMonitor: Any?
        var userScrolledDuringRestore = false
        var appliedRemotePolicy: Bool?
        var isBlockingInPlace = false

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
                loadedRenderedHTML = nil
            }

            reloadIfNeeded()

            // 若仅邮件头变化（如补翻标题完成、翻译状态转圈切换），原地更新不重载页面。
            if let headerPayload, headerPayload != lastHeaderPayload, loadedRenderedHTML != nil {
                lastHeaderPayload = headerPayload
                webView?.evaluateJavaScript(
                    MailHeaderInjector.updateScript(payload: headerPayload),
                    in: nil,
                    in: .defaultClient,
                    completionHandler: nil
                )
            }

            // 图片翻译状态变化全部走 Shadow DOM 原位更新，绝不重载整页 HTML。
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

        // MARK: - 加载编排

        func reloadIfNeeded() {
            guard let webView else { return }

            // 要拦截、但规则还没挂上 —— 先别加载，避免在规则就位前发出远程图片请求。
            if appliedRemotePolicy == false, !isBlockingInPlace { return }

            if currentHTML == lastSourceHTML, loadedRenderedHTML != nil {
                return
            }
            if currentHTML != lastSourceHTML {
                retainedImageResults = presentation?.results ?? [:]
            }

            let rendered = prepareRenderedHTML(from: currentHTML)
            guard loadedRenderedHTML != rendered else { return }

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

        func loadRendered(_ rendered: String, scrollTo point: CGPoint?) {
            guard let webView else { return }
            let renderedToLoad = prepareRenderedHTML(from: currentHTML)
            pendingScroll = point
            loadedRenderedHTML = renderedToLoad
            loadGeneration += 1
            let generation = loadGeneration
            loadStartedAt = Date()
            revealFallbackWork?.cancel()
            revealFallbackWork = nil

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
    }
}
