// Native WebKit regression check for EmailWebView reveal under slow/hanging remote subresources.
// make check-webview-reveal
// Runs the production EmailWebView + MailHeaderInjector + ReplyQuoteCollapser against a local
// server whose 1x1 tracking pixel intentionally hangs for 5s (simulating read-duration pixels).
import AppKit
import EmailCore
import Foundation
import Network
import TranslationCore
import WebKit

private final class HangingPixelServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mailingo.check-webview-reveal.server")
    private let holdSeconds: TimeInterval
    private var activeConnections: [NWConnection] = []
    private(set) var port: UInt16 = 0
    private(set) var requestCount = 0

    init(holdSeconds: TimeInterval = 5.0) throws {
        self.holdSeconds = holdSeconds
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        var startError: Error?

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            case .failed(let error):
                startError = error
                ready.signal()
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }

        listener.start(queue: queue)
        ready.wait()
        if let startError { throw startError }
        guard port != 0 else { throw NSError(domain: "HangingPixelServer", code: 1) }
        return port
    }

    func stop() {
        queue.sync {
            for connection in activeConnections {
                connection.cancel()
            }
            activeConnections.removeAll()
            listener.cancel()
        }
    }

    private func handle(_ connection: NWConnection) {
        activeConnections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, _, _ in
            guard let self else { return }
            self.requestCount += 1
            // Intentionally hold the response open to mimic read-duration tracking pixels.
            self.queue.asyncAfter(deadline: .now() + self.holdSeconds) { [weak self] in
                guard let self else { return }
                let gif: [UInt8] = [
                    0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
                    0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x00,
                    0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02, 0x02,
                    0x44, 0x01, 0x00, 0x3B
                ]
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\nContent-Length: \(gif.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(contentsOf: gif)
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                self.activeConnections.removeAll { $0 === connection }
            }
        }
    }
}

@MainActor
private final class RevealCheck {
    private let server: HangingPixelServer
    private let port: UInt16
    private let coordinator: EmailWebView.Coordinator
    private let webView: WKWebView
    private let window: NSWindow
    private var stage = 0
    private var stageStarted = Date()
    private var pollTimer: Timer?

    init() throws {
        server = try HangingPixelServer(holdSeconds: 5.0)
        port = try server.start()
        coordinator = EmailWebView.Coordinator(
            inlineResources: [:],
            presentation: nil,
            headerPayload: nil
        )
        webView = EmailWebView.makeConfiguredWebView(coordinator: coordinator)
        webView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        window.orderFrontRegardless()
    }

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            self?.fail("overall timeout")
        }
        warmUpWebContentThenRun()
    }

    /// 预热 WebKit WebContent XPC 进程：CI 虚拟机冷启动首个 WebView 进程可能超过 0.45s 兜底显影时限，
    /// 预热后再进入 stage 1 计时，才能准确测出 EmailWebView 在慢像素下的真实显影表现。
    private func warmUpWebContentThenRun() {
        let warmupHTML = "<!DOCTYPE html><html><body><p id=\"warmup\">ready</p></body></html>"
        coordinator.update(
            html: warmupHTML,
            inlineResources: [:],
            allowsRemoteContent: false,
            headerPayload: nil,
            presentation: nil
        )
        let started = Date()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if Date().timeIntervalSince(started) > 8.0 {
                    self.fail("WebContent warmup timed out")
                    return
                }
                self.webView.evaluateJavaScript(
                    "document.getElementById('warmup')?.textContent || ''",
                    in: nil,
                    in: .defaultClient
                ) { [weak self] result in
                    Task { @MainActor in
                        guard let self else { return }
                        if case .success(let text as String) = result, text == "ready" {
                            self.pollTimer?.invalidate()
                            self.pollTimer = nil
                            self.loadStage(1)
                        }
                    }
                }
            }
        }
    }

    private func loadStage(_ nextStage: Int) {
        stage = nextStage
        stageStarted = Date()
        let subject = nextStage == 1 ? "First email with hanging pixel" : "Second email with hanging pixel"
        let html = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head><body>
        <p id="body-text">Message \(nextStage) body ready immediately.</p>
        <div class="gmail_quote"><p>Previous quoted thread</p></div>
        <script>document.body.dataset.untrusted = "ran";</script>
        <img src="http://127.0.0.1:\(port)/hang-pixel-\(nextStage).gif" width="1" height="1" style="display:none!important">
        </body></html>
        """
        let payload = MailHeaderInjector.Payload(
            initials: "T\(nextStage)",
            senderName: "Test Sender \(nextStage)",
            senderAddress: "sender\(nextStage)@example.test",
            rawFrom: "Test Sender \(nextStage) <sender\(nextStage)@example.test>",
            subject: subject,
            subjectLineLimit: 2,
            recipientSummary: "Reader",
            rawTo: "reader@example.test",
            rawCc: "",
            dateDisplay: "07:45",
            dateDetail: "2026-12-29 07:45",
            paneTag: "",
            isTranslating: false,
            showsDiagnostics: false,
            diagnosticSubtitle: "",
            accentHex: nil,
            messageID: "stage-\(nextStage)"
        )
        coordinator.update(
            html: html,
            inlineResources: [:],
            allowsRemoteContent: true,
            headerPayload: payload,
            presentation: nil
        )
        startPollingReveal(expectedSubject: subject)
    }

    private func startPollingReveal(expectedSubject: String) {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkReveal(expectedSubject: expectedSubject)
            }
        }
    }

    private func checkReveal(expectedSubject: String) {
        let elapsed = Date().timeIntervalSince(stageStarted)
        if elapsed > 2.5 {
            fail("stage \(stage) failed to reveal with ready DOM within 2.50s (alpha=\(webView.alphaValue)) while 5s pixel was hanging")
            return
        }
        guard webView.alphaValue >= 0.99 else { return }

        let checkScript = """
        (() => {
            const host = document.getElementById('mailingo-mail-header-host');
            const subject = host?.shadowRoot?.querySelector('.subject')?.textContent || '';
            const quote = document.querySelector('details[data-mailingo-quote]');
            const bodyText = document.getElementById('body-text')?.textContent || '';
            return {
                hasHeader: !!host,
                subject,
                bodyText,
                quoteCollapsed: !!quote && !quote.open,
                untrustedRan: !!document.body.dataset.untrusted
            };
        })()
        """
        webView.evaluateJavaScript(checkScript, in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self, self.pollTimer != nil else { return }
                guard case .success(let value) = result,
                      let dict = value as? [String: Any] else {
                    return
                }
                if dict["untrustedRan"] as? Bool == true {
                    self.fail("stage \(self.stage) allowed untrusted email script to run: \(dict)")
                    return
                }
                guard dict["hasHeader"] as? Bool == true,
                      dict["subject"] as? String == expectedSubject,
                      dict["quoteCollapsed"] as? Bool == true else {
                    // 兜底显影可能在慢机上略早于 DOM 注入完成，继续在 2.5s 预算内轮询（仍远小于 5s 挂起像素）
                    return
                }
                self.pollTimer?.invalidate()
                self.pollTimer = nil
                let finalElapsed = Date().timeIntervalSince(self.stageStarted)
                print(String(format: "PASS stage %d: revealed in %.3fs while 5s pixel still hanging (header + collapsed quote ready, email JS blocked)", self.stage, finalElapsed))
                if self.stage == 1 {
                    self.loadStage(2)
                } else {
                    self.server.stop()
                    print("PASS: EmailWebView reveals immediately on DOM ready even with hanging remote pixels")
                    exit(0)
                }
            }
        }
    }

    private func fail(_ message: String) {
        pollTimer?.invalidate()
        server.stop()
        print("FAIL: \(message)")
        exit(1)
    }
}

@main
struct Main {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let check = try RevealCheck()
        check.start()
        withExtendedLifetime(check) { app.run() }
    }
}
