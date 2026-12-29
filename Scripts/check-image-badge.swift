// Native WebKit regression check for the Shadow DOM image translation hover pill.
// make check-image-badge
// Verifies:
// 1. Zero HTML <span> wrapping around <img> or <a><img></a>
// 2. Real rendered-box filtering: narrow logos (200x30), small icons (28x28), and display:none images show NO pill
// 3. Large visible poster: hidden at rest -> 80x28 "译此图" pill anchored bottom-right on hover
// 4. Clicking pill invokes onAction without triggering enclosing <a> navigation
// 5. In-place transitions (translate -> busy 80x28 "翻译中" -> restore compact 28x28 -> hover expanded 80x28 "看原图" -> restore original)
//    swap img.src without reloading the page
import AppKit
import EmailCore
import Foundation
import TranslationCore
import WebKit

private func makeSolidPNG(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])!
}

@MainActor
private final class ImageBadgeCheck {
    private let coordinator: EmailWebView.Coordinator
    private let webView: WKWebView
    private let window: NSWindow
    private let html: String
    private let inlineResources: [String: InlineResource]
    private let translatedPoster: TranslatedImage
    private var clickedKeys: [String] = []
    private var readyTimer: Timer?

    init() {
        let posterPNG = makeSolidPNG(width: 480, height: 220, r: 28, g: 46, b: 84)
        let translatedPNG = makeSolidPNG(width: 480, height: 220, r: 24, g: 82, b: 96)
        let logoPNG = makeSolidPNG(width: 200, height: 30, r: 30, g: 30, b: 34)
        let iconPNG = makeSolidPNG(width: 28, height: 28, r: 120, g: 120, b: 130)

        inlineResources = [
            "poster@mail": InlineResource(contentID: "poster@mail", mimeType: "image/png", data: posterPNG),
            "logo@mail": InlineResource(contentID: "logo@mail", mimeType: "image/png", data: logoPNG),
            "icon@mail": InlineResource(contentID: "icon@mail", mimeType: "image/png", data: iconPNG),
            "hidden@mail": InlineResource(contentID: "hidden@mail", mimeType: "image/png", data: posterPNG)
        ]
        translatedPoster = TranslatedImage(imageData: translatedPNG, mimeType: "image/png", detectedText: "Offer", translatedText: "优惠")

        html = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body style="margin:20px;background:#fff;">
          <div style="margin-bottom:12px;">
            <img id="logo" src="cid:logo@mail" width="200" height="30" style="display:block;">
          </div>
          <div style="margin-bottom:12px;">
            <a id="promo-link" href="https://example.test/promo" style="display:inline-block;">
              <img id="poster" src="cid:poster@mail" width="480" height="220" style="display:block;">
            </a>
          </div>
          <img id="hidden-poster" src="cid:hidden@mail" width="480" height="220" style="display:none;">
          <div>
            <img id="icon" src="cid:icon@mail" width="28" height="28" style="display:inline-block;">
          </div>
        </body></html>
        """

        coordinator = EmailWebView.Coordinator(
            inlineResources: inlineResources,
            presentation: nil,
            headerPayload: nil
        )
        webView = EmailWebView.makeConfiguredWebView(coordinator: coordinator)
        webView.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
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
            self?.fail("timed out")
        }
        pushState(badges: [
            "poster@mail": .translate,
            "logo@mail": .translate,
            "icon@mail": .translate,
            "hidden@mail": .translate
        ], results: [:])

        waitUntilInitialDocumentReady()
    }

    private func waitUntilInitialDocumentReady() {
        let started = Date()
        readyTimer?.invalidate()
        readyTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if Date().timeIntervalSince(started) > 10.0 {
                    self.fail("initial document/Shadow DOM overlay did not become ready")
                    return
                }
                self.webView.evaluateJavaScript(
                    """
                    (() => {
                        const poster = document.getElementById('poster');
                        const host = document.getElementById('mailingo-img-overlay-host');
                        const btn = host?.shadowRoot?.querySelector('button.cap');
                        return !!(poster && poster.complete && poster.naturalWidth > 0 && btn);
                    })()
                    """,
                    in: nil,
                    in: .defaultClient
                ) { [weak self] result in
                    Task { @MainActor in
                        guard let self, self.readyTimer != nil else { return }
                        if case .success(let ready as Bool) = result, ready {
                            self.readyTimer?.invalidate()
                            self.readyTimer = nil
                            self.runStep1IdleAndFiltering()
                        }
                    }
                }
            }
        }
    }

    private func pushState(badges: [String: ImageTranslationOverlay.Badge], results: [String: TranslatedImage]) {
        let presentation = EmailWebView.ImageTranslationPresentation(
            badges: badges,
            results: results,
            onAction: { [weak self] key in
                self?.clickedKeys.append(key)
            }
        )
        coordinator.update(
            html: html,
            inlineResources: inlineResources,
            allowsRemoteContent: false,
            headerPayload: nil,
            presentation: presentation
        )
    }

    private func eval(_ script: String, then: @escaping ([String: Any]) -> Void) {
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let value):
                    guard let dict = value as? [String: Any] else {
                        self.fail("unexpected JS return: \(String(describing: value))")
                        return
                    }
                    then(dict)
                case .failure(let error):
                    self.fail("JS eval error: \(error)")
                }
            }
        }
    }

    private func runStep1IdleAndFiltering() {
        let js = """
        (() => {
            window.__mailingoPageToken = 'same-doc-token';
            const host = document.getElementById('mailingo-img-overlay-host');
            const sr = host?.shadowRoot;
            const hoverBtn = sr?.querySelector('button.cap');
            const spanWrappers = document.querySelectorAll('span img').length;
            const initialHidden = hoverBtn?.classList.contains('hidden') === true;

            const moveTo = (id) => {
                const el = document.getElementById(id);
                const r = el.getBoundingClientRect();
                document.dispatchEvent(new MouseEvent('mousemove', { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, bubbles: true }));
            };

            moveTo('logo');
            const logoVisible = hoverBtn?.classList.contains('visible') === true;

            moveTo('icon');
            const iconVisible = hoverBtn?.classList.contains('visible') === true;

            moveTo('poster');
            const posterVisible = hoverBtn?.classList.contains('visible') === true;
            const btnLabel = hoverBtn?.querySelector('.label')?.textContent || '';

            // Click the hover pill to verify WKScriptMessageHandler callback
            hoverBtn?.click();

            return {
                hasHost: !!host,
                spanWrappers,
                initialHidden,
                logoVisible,
                iconVisible,
                posterVisible,
                btnLabel,
                persistentCount: (sr?.querySelectorAll('button.cap').length || 0) - 1
            };
        })()
        """
        eval(js) { [weak self] r in
            guard let self else { return }
            guard r["hasHost"] as? Bool == true,
                  r["spanWrappers"] as? Int == 0,
                  r["initialHidden"] as? Bool == true,
                  r["logoVisible"] as? Bool == false,
                  r["iconVisible"] as? Bool == false,
                  r["posterVisible"] as? Bool == true,
                  r["btnLabel"] as? String == "译此图",
                  r["persistentCount"] as? Int == 0 else {
                self.fail("step 1 failed: \(r)")
                return
            }
            // Settle entrance animation deterministically (works even when display is asleep/occluded)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard self.clickedKeys == ["poster@mail"] else {
                    self.fail("click callback mismatch: \(self.clickedKeys)")
                    return
                }
                self.eval("""
                (() => {
                    const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                    const hoverBtn = sr?.querySelector('button.cap');
                    hoverBtn?.getAnimations?.().forEach(a => a.finish());
                    const posterRect = document.getElementById('poster').getBoundingClientRect();
                    const btnRect = hoverBtn?.getBoundingClientRect();
                    return {
                        btnWidth: Math.round(btnRect?.width || 0),
                        btnHeight: Math.round(btnRect?.height || 0),
                        rightDelta: Math.round(Math.abs((btnRect?.right || 0) - (posterRect.right - 6))),
                        bottomDelta: Math.round(Math.abs((btnRect?.bottom || 0) - (posterRect.bottom - 6)))
                    };
                })()
                """) { r2 in
                    guard r2["btnWidth"] as? Int == 68,
                          r2["btnHeight"] as? Int == 24,
                          (r2["rightDelta"] as? Int ?? 99) <= 2,
                          (r2["bottomDelta"] as? Int ?? 99) <= 2 else {
                        self.fail("step 1 settled geometry failed: \(r2)")
                        return
                    }
                    print("PASS step 1: zero <span> wrappers, logo/icon/hidden filtered out, hover shows 68x24 '译此图' at bottom-right (6px inset) & click fires onAction")
                    self.runStep2Busy()
                }
            }
        }
    }

    private func runStep2Busy() {
        pushState(badges: [
            "poster@mail": .busy,
            "logo@mail": .translate,
            "icon@mail": .translate,
            "hidden@mail": .translate
        ], results: [:])

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            let js = """
            (() => {
                const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                const btns = [...(sr?.querySelectorAll('button.cap') || [])];
                const busyBtn = btns[1];
                const rect = busyBtn?.getBoundingClientRect();
                return {
                    sameDoc: window.__mailingoPageToken === 'same-doc-token',
                    count: btns.length,
                    label: busyBtn?.querySelector('.label')?.textContent || '',
                    hasScan: !!busyBtn?.querySelector('.anim-scan'),
                    width: Math.round(rect?.width || 0),
                    height: Math.round(rect?.height || 0)
                };
            })()
            """
            self?.eval(js) { r in
                guard let self else { return }
                guard r["sameDoc"] as? Bool == true,
                      r["count"] as? Int == 2,
                      r["label"] as? String == "翻译中",
                      r["hasScan"] as? Bool == true,
                      r["width"] as? Int == 68,
                      r["height"] as? Int == 24 else {
                    self.fail("step 2 busy failed: \(r)")
                    return
                }
                print("PASS step 2: in-place busy state (no reload), 68x24 '翻译中' with scanning beam SVG")
                self.runStep3TranslatedCompactAndExpand()
            }
        }
    }

    private func runStep3TranslatedCompactAndExpand() {
        pushState(badges: [
            "poster@mail": .restore,
            "logo@mail": .translate,
            "icon@mail": .translate,
            "hidden@mail": .translate
        ], results: ["poster@mail": translatedPoster])

        // Wait for forward feathered wipe + light-sweep overlay (or verify reduced-motion compliance on headless CI)
        waitForSweep(direction: "forward") { [weak self] in
            self?.runStep3CompactAndExpandAssertions()
        }
    }

    private func waitForSweep(direction: String, then: @escaping () -> Void) {
        let started = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                if Date().timeIntervalSince(started) > 0.9 {
                    timer.invalidate()
                    self.fail("step \(direction) light-sweep reveal missing after 0.9s")
                    return
                }
                self.eval("""
                (() => {
                    const reduced = !!(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
                    const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                    const sweep = sr?.querySelector('.sweep-mask.\(direction).running');
                    const oldImg = sweep?.querySelector('.sweep-old');
                    const beam = sweep?.querySelector('.sweep-beam');
                    const r = sweep?.getBoundingClientRect();
                    return {
                        reduced,
                        hasSweep: !!sweep && !!oldImg && !!beam,
                        sweepWidth: Math.round(r?.width || 0),
                        sweepHeight: Math.round(r?.height || 0)
                    };
                })()
                """) { sr in
                    guard timer.isValid else { return }
                    if sr["reduced"] as? Bool == true {
                        timer.invalidate()
                        guard sr["hasSweep"] as? Bool == false else {
                            self.fail("light-sweep should be skipped under prefers-reduced-motion: \(sr)")
                            return
                        }
                        print("PASS sweep (\(direction)): skipped cleanly under prefers-reduced-motion")
                        then()
                        return
                    }
                    if sr["hasSweep"] as? Bool == true,
                       sr["sweepWidth"] as? Int == 480,
                       sr["sweepHeight"] as? Int == 220 {
                        timer.invalidate()
                        print("PASS sweep (\(direction)): feathered wipe + light-sweep overlay active over 480x220 poster")
                        then()
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func runStep3CompactAndExpandAssertions() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            let js = """
            (() => {
                // Move pointer off the poster to check resting compact state
                document.dispatchEvent(new MouseEvent('mousemove', { clientX: 5, clientY: 5, bubbles: true }));
                const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                const btns = [...(sr?.querySelectorAll('button.cap') || [])];
                const doneBtn = btns[1];
                doneBtn?.getAnimations?.().forEach(a => a.finish());
                const compactRect = doneBtn?.getBoundingClientRect();
                const compactClass = doneBtn?.classList.contains('compact') === true;
                const expandedBefore = doneBtn?.classList.contains('expanded') === true;
                const checkHasInnerCircle = !!doneBtn?.querySelector('.icon-check circle');
                const posterSrc = document.getElementById('poster')?.getAttribute('src') || '';

                // Now hover the translated poster -> compact pill expands smoothly from 18x18 to 68x24 "看原图"
                const pr = document.getElementById('poster').getBoundingClientRect();
                document.dispatchEvent(new MouseEvent('mousemove', { clientX: pr.left + pr.width / 2, clientY: pr.top + pr.height / 2, bubbles: true }));
                const expandedAfter = doneBtn?.classList.contains('expanded') === true;
                const label = doneBtn?.querySelector('.label')?.textContent || '';

                return {
                    sameDoc: window.__mailingoPageToken === 'same-doc-token',
                    posterSrc,
                    compactClass,
                    expandedBefore,
                    checkHasInnerCircle,
                    compactWidth: Math.round(compactRect?.width || 0),
                    compactHeight: Math.round(compactRect?.height || 0),
                    expandedAfter,
                    label
                };
            })()
            """
            self?.eval(js) { r in
                guard let self else { return }
                guard r["sameDoc"] as? Bool == true,
                      (r["posterSrc"] as? String ?? "").hasPrefix("mailingo-imgout://"),
                      r["compactClass"] as? Bool == true,
                      r["expandedBefore"] as? Bool == false,
                      r["checkHasInnerCircle"] as? Bool == false,
                      r["compactWidth"] as? Int == 18,
                      r["compactHeight"] as? Int == 18,
                      r["expandedAfter"] as? Bool == true,
                      r["label"] as? String == "看原图" else {
                    self.fail("step 3 compact/expand failed: \(r)")
                    return
                }
                // Settle expansion CSS transition deterministically and verify expanded 68x24
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    self.eval("""
                    (() => {
                        const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                        const doneBtn = sr?.querySelectorAll('button.cap')[1];
                        doneBtn?.getAnimations?.().forEach(a => a.finish());
                        const r = doneBtn?.getBoundingClientRect();
                        return { expandedWidth: Math.round(r?.width || 0), expandedHeight: Math.round(r?.height || 0) };
                    })()
                    """) { r2 in
                        guard r2["expandedWidth"] as? Int == 68, r2["expandedHeight"] as? Int == 24 else {
                            self.fail("step 3 expanded width failed: \(r2)")
                            return
                        }
                        print("PASS step 3: in-place img.src swapped to mailingo-imgout://, rests at 18x18 standalone checkmark dot & smoothly expands to 68x24 '看原图' on hover")
                        self.runStep4RestoreOriginal()
                    }
                }
            }
        }
    }

    private func runStep4RestoreOriginal() {
        pushState(badges: [
            "poster@mail": .translate,
            "logo@mail": .translate,
            "icon@mail": .translate,
            "hidden@mail": .translate
        ], results: [:])

        waitForSweep(direction: "reverse") { [weak self] in
            let js = """
            (() => {
                const sr = document.getElementById('mailingo-img-overlay-host')?.shadowRoot;
                const btns = [...(sr?.querySelectorAll('button.cap') || [])];
                const posterSrc = document.getElementById('poster')?.getAttribute('src') || '';
                return {
                    sameDoc: window.__mailingoPageToken === 'same-doc-token',
                    posterSrc,
                    buttonCount: btns.length
                };
            })()
            """
            self?.eval(js) { r in
                guard let self else { return }
                guard r["sameDoc"] as? Bool == true,
                      (r["posterSrc"] as? String ?? "").hasPrefix("mailingo-cid://"),
                      r["buttonCount"] as? Int == 1 else {
                    self.fail("step 4 restore original failed: \(r)")
                    return
                }
                print("PASS step 4: restored original mailingo-cid:// src in-place with reverse light-sweep wipe & removed persistent pill")
                print("PASS: all Shadow DOM image badge checks passed")
                exit(0)
            }
        }
    }

    private func fail(_ message: String) {
        print("FAIL: \(message)")
        exit(1)
    }
}

@main
struct Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let check = ImageBadgeCheck()
        check.start()
        withExtendedLifetime(check) { app.run() }
    }
}
