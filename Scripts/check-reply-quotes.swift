// Native WebKit regression check for reply-history disclosures.
// make check-reply-quotes
// Uses synthetic mail only; verifies app scripts while email scripts stay disabled.
import AppKit
import WebKit
import Foundation
import EmailCore

@MainActor
final class FoldCheck: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    let window: NSWindow
    var index = 0
    var restoring = false
    let previewURL: URL
    let cases: [(String, String, Int)]
    init(previewURL: URL, fixtureURL: URL) throws {
        self.previewURL = previewURL
        let wordReply = try String(contentsOf: fixtureURL, encoding: .utf8)
        let raw = Data("Content-Type: text/html; charset=utf-8\r\n\r\n\(wordReply)".utf8)
        let analysis = try EmailInspector.analyze(rawMessage: raw)
        let translated = try EmailInspector.apply(
            translations: [0: "维护将于明天上午 10 点开始。", 1: "运维团队"],
            to: analysis
        ).splicedHTML
        cases = [
            ("Outlook", "<div><p id='current'>Current reply</p><div id='divRplyFwdMsg'><b>From:</b> Alex</div><p id='old'>Old reply</p></div>", 1),
            ("Apple inline", "<p id='current'>First reply</p><div>On Monday, Alex wrote:</div><blockquote type='cite'><p id='old'>Old reply</p><blockquote type='cite'>Older reply</blockquote></blockquote><p id='inline'>Another current reply</p>", 1),
            ("Gmail", "<p id='current'>Current reply</p><div class='gmail_quote'><p id='old'>Old reply</p></div>", 1),
            ("Plain inline", "<p id='current'>Current reply<br><span class='gmail_quote' id='old'>&gt; Old reply</span><br><span class='gmail_quote'>&gt; Older reply</span><br><span id='inline'>Another current reply</span></p>", 1),
            ("Plain separator", "<p id='current'>Current reply<br>On Monday, Alex wrote:<br><span id='old'>Old reply</span></p>", 1),
            ("Ordinary quote", "<p id='current'>Review this quote</p><blockquote id='old'>Literary quote</blockquote>", 0),
            ("Table tail", "<table><tbody><tr><td><p id='current'>Current reply</p><div id='divRplyFwdMsg'>From: Alex</div><p id='old'>Old reply</p></td></tr></tbody></table>", 1),
            ("Word Outlook original", wordReply + "<div class='mailingo-attachments' id='inline'>Current attachment</div>", 1),
            ("Signature divider", "<p id='current'>Current reply</p><hr><p>From: Our team<br>Contact us for details.</p><p id='inline'>Current follow-up</p>", 0),
            ("Word Outlook translated", translated, 1)
        ]
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 620, height: 300), configuration: config)
        window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.contentView = webView
        window.orderFrontRegardless()
        webView.navigationDelegate = self
    }
    func load() {
        let fixture = cases[index]
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: ReplyQuoteCollapser.script(expandedIDs: restoring ? ["0"] : []), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let html = "<html><body style='font:15px -apple-system; padding:18px'><h3>\(fixture.0)</h3>\(fixture.1)<script>document.body.dataset.untrusted = 'ran'</script></body></html>"
        webView.loadHTMLString(ReplyQuotePolicy.markOutlookHistoryForRendering(in: html), baseURL: nil)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("document.querySelectorAll('details[data-mailingo-quote]').length") { result, error in
            guard error == nil, let count = result as? Int, count == self.cases[self.index].2 else {
                print("FAIL collapse \(self.cases[self.index].0): \(String(describing: result)) \(String(describing: error))")
                exit(1)
            }
            if self.restoring {
                webView.evaluateJavaScript(ReplyQuoteCollapser.expandedStateScript) { result, error in
                    guard error == nil, (result as? [String]) == ["0"] else { print("FAIL restored disclosure"); exit(1) }
                    print("PASS restored expanded state: \(self.cases[self.index].0)")
                self.snapshotIfNeeded()
                }
                return
            }
            webView.evaluateJavaScript("""
            (() => {
                const d = document.querySelector('details[data-mailingo-quote]');
                const old = document.getElementById('old');
                const current = document.getElementById('current');
                const inline = document.getElementById('inline');
                const closed = !d || !d.open;
                const currentVisible = !current.closest('details[data-mailingo-quote]');
                const inlineVisible = !inline || !inline.closest('details[data-mailingo-quote]');
                const oldHidden = !d || !!old.closest('details[data-mailingo-quote]');
                if (d) d.querySelector('summary').click();
                const opens = !d || d.open;
                if (d) d.querySelector('summary').click();
                const closingStarted = !d || !d.open || d.dataset.closing === '1';
                return closed && currentVisible && inlineVisible && oldHidden && opens && closingStarted && !document.body.dataset.untrusted;
            })()
            """) { result, error in
                guard error == nil, (result as? Bool) == true else { print("FAIL behavior \(self.cases[self.index].0): \(String(describing: result)) \(String(describing: error))"); exit(1) }
                let finishCheck = {
                    webView.evaluateJavaScript("(() => { const d = document.querySelector('details[data-mailingo-quote]'); return !d || !d.open; })()") { closedResult, closedError in
                        guard closedError == nil, (closedResult as? Bool) == true else {
                            print("FAIL close finish \(self.cases[self.index].0): \(String(describing: closedResult)) \(String(describing: closedError))")
                            exit(1)
                        }
                        print("PASS \(self.cases[self.index].0): default closed, animated toggle works, current reply visible, email scripts disabled")
                        self.snapshotIfNeeded()
                    }
                }
                if self.cases[self.index].2 > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.50, execute: finishCheck)
                } else {
                    finishCheck()
                }
            }
        }
    }
    func snapshotIfNeeded() {
        guard index == cases.count - 1 else { advance(); return }
        let output = restoring
            ? previewURL.deletingPathExtension().appendingPathExtension("expanded.png")
            : previewURL
        webView.takeSnapshot(with: nil) { image, error in
            guard error == nil, let tiff = image?.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                print("FAIL Outlook snapshot: \(String(describing: error))")
                exit(1)
            }
            do { try png.write(to: output) } catch { print("FAIL writing snapshot: \(error)"); exit(1) }
            self.advance()
        }
    }
    func advance() {
        if !restoring && cases[index].2 > 0 {
            restoring = true
            load()
            return
        }
        restoring = false
        index += 1
        if index == cases.count { print("PASS all \(cases.count) WebKit fixtures"); exit(0) }
        load()
    }
}
@main struct Main {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            print("Usage: check-reply-quotes <preview.png> <outlook-word-reply.html>")
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let check = try FoldCheck(
            previewURL: URL(fileURLWithPath: CommandLine.arguments[1]),
            fixtureURL: URL(fileURLWithPath: CommandLine.arguments[2])
        )
        check.load()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { print("FAIL timed out"); exit(1) }
        app.run()
    }
}
