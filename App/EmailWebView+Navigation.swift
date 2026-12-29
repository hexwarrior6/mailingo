import AppKit
import EmailCore
import Foundation
import os
import WebKit

/// 宿主脚本回执、DOM 就绪显影、导航策略、崩溃恢复与滚动位置钉位。
extension EmailWebView.Coordinator: WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {

    // MARK: - WKScriptMessageHandler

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
        if let number = message.body as? NSNumber {
            generation = number.intValue
        } else if let intVal = message.body as? Int {
            generation = intVal
        } else {
            return
        }
        guard generation == loadGeneration else { return }
        applyScrollRestore()
        revealIfNeeded(generation: generation, reason: "dom-ready")
    }

    func revealIfNeeded(generation: Int, reason: String) {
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

    // MARK: - WKUIDelegate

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

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let generation = loadGeneration
        let elapsedMs = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        Self.loadTrace.notice("didFinish gen=\(generation) elapsed=\(elapsedMs)ms")

        let runCollapse = { [weak self] in
            guard let self else { return }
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

    /// 邮件里的链接一律交给默认浏览器打开，绝不在这个小窗格里导航走。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if (navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil),
           let url = navigationAction.request.url {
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

    // MARK: - 滚动恢复与用户滚动监听

    func scheduleScrollRestoration() {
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

    func applyScrollRestore() {
        guard let point = pendingScroll else { return }
        webView?.evaluateJavaScript(
            "window.scrollTo(\(point.x), \(point.y))",
            completionHandler: nil
        )
    }

    func startUserScrollMonitor() {
        guard scrollEventMonitor == nil else { return }
        userScrolledDuringRestore = false
        scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.userScrolledDuringRestore = true
            self?.stopUserScrollMonitor()
            return event
        }
    }

    func stopUserScrollMonitor() {
        if let monitor = scrollEventMonitor {
            NSEvent.removeMonitor(monitor)
            scrollEventMonitor = nil
        }
    }
}
