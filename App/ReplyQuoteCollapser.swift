import Foundation
import EmailCore

/// Trusted rendering code, evaluated by the app while email-authored scripts remain disabled.
/// Uses native <details>: mouse and keyboard toggling require no email JavaScript.
enum ReplyQuoteCollapser {
    static let expandedStateScript = #"Array.from(document.querySelectorAll('details[data-mailingo-quote][open]:not([data-closing])'), d => d.dataset.mailingoQuote)"#

    static func script(expandedIDs: [String] = []) -> String {
        let json = String(data: try! JSONSerialization.data(withJSONObject: expandedIDs), encoding: .utf8)!
        return "(" + implementation + ")(" + json + ", '\(ReplyQuotePolicy.outlookHistoryAttribute)')"
    }

    private static let implementation = #"""
    (expandedIDs, outlookHistoryAttribute) => {
        const body = document.body;
        if (!body) return 0;
        if (body.querySelector('details[data-mailingo-quote]')) return body.querySelectorAll('details[data-mailingo-quote]').length;
        const quoteSelector = 'blockquote[type="cite" i], .gmail_quote, .gmail_quote_container, .yahoo_quoted, .protonmail_quote, .moz-cite-prefix';
        const tailSelector = '[id="divRplyFwdMsg" i], [id="appendonsend" i]';
        const outlookDivider = body.querySelector('[' + outlookHistoryAttribute + ']');
        const attribution = text => /^On\s+.+(?:wrote|sent):\s*$/i.test(text.trim()) || /^-{2,}\s*(?:Original Message|原始邮件|原始郵件)\s*-{2,}$/i.test(text.trim());
        const opened = new Set(expandedIDs);
        const reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
        const DURATION = reduceMotion ? 0 : 320;
        const easeOutCubic = t => 1 - Math.pow(1 - t, 3);
        let nextID = 0;
        const style = document.createElement('style');
        style.textContent = `
        details[data-mailingo-quote] {
            display: block !important;
            margin: 18px 0 6px !important;
            padding: 0 !important;
            border: 0 !important;
            background: transparent !important;
            box-shadow: none !important;
        }
        details[data-mailingo-quote] > summary {
            display: flex !important;
            align-items: center !important;
            justify-content: center !important;
            gap: 12px !important;
            width: 100% !important;
            list-style: none !important;
            cursor: pointer !important;
            margin: 0 !important;
            padding: 6px 0 !important;
            border: 0 !important;
            background: transparent !important;
            box-shadow: none !important;
            user-select: none !important;
            -webkit-user-select: none !important;
            font: 400 12px/1.2 -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif !important;
            color: rgba(60, 60, 67, 0.58) !important;
            letter-spacing: 0.01em !important;
            transition: color 0.16s ease !important;
        }
        details[data-mailingo-quote] > summary::before,
        details[data-mailingo-quote] > summary::after {
            content: "" !important;
            flex: 1 1 auto !important;
            height: 1px !important;
            background: rgba(60, 60, 67, 0.14) !important;
            transition: background-color 0.16s ease !important;
        }
        details[data-mailingo-quote] > summary::-webkit-details-marker { display: none !important; }
        details[data-mailingo-quote] > summary::marker { content: ""; }
        details[data-mailingo-quote] > summary .mailingo-quote-label {
            display: inline-flex !important;
            align-items: center !important;
            gap: 4px !important;
            padding: 0 !important;
            margin: 0 !important;
            border: 0 !important;
            border-radius: 0 !important;
            background: transparent !important;
            color: inherit !important;
            white-space: nowrap !important;
        }
        details[data-mailingo-quote] > summary .mailingo-quote-chevron {
            display: inline-block !important;
            width: 11px !important;
            height: 11px !important;
            flex-shrink: 0 !important;
            opacity: 0.8 !important;
            transition: transform 0.24s cubic-bezier(0.22, 1, 0.36, 1) !important;
        }
        details[data-mailingo-quote][open]:not([data-closing]) > summary .mailingo-quote-chevron {
            transform: rotate(180deg) !important;
        }
        details[data-mailingo-quote] > summary:hover {
            color: rgba(28, 28, 30, 0.90) !important;
        }
        details[data-mailingo-quote] > summary:hover::before,
        details[data-mailingo-quote] > summary:hover::after {
            background: rgba(60, 60, 67, 0.26) !important;
        }
        details[data-mailingo-quote] > summary:focus-visible {
            outline: none !important;
        }
        details[data-mailingo-quote] > summary:focus-visible .mailingo-quote-label {
            outline: 2px solid #007aff !important;
            outline-offset: 3px !important;
            border-radius: 3px !important;
        }
        details[data-mailingo-quote] > summary .mailingo-quote-open { display: none !important; }
        details[data-mailingo-quote][open]:not([data-closing]) > summary .mailingo-quote-open { display: inline !important; }
        details[data-mailingo-quote][open]:not([data-closing]) > summary .mailingo-quote-closed { display: none !important; }
        .mailingo-quote-body {
            will-change: height, opacity;
        }
        .mailingo-quote-inner {
            padding-top: 10px;
            will-change: transform;
        }
        @media (prefers-reduced-motion: reduce) {
            details[data-mailingo-quote] > summary,
            details[data-mailingo-quote] > summary::before,
            details[data-mailingo-quote] > summary::after,
            details[data-mailingo-quote] > summary .mailingo-quote-chevron {
                transition: none !important;
            }
        }
        @media (prefers-color-scheme: dark) {
            details[data-mailingo-quote] > summary {
                color: rgba(235, 235, 245, 0.56) !important;
            }
            details[data-mailingo-quote] > summary::before,
            details[data-mailingo-quote] > summary::after {
                background: rgba(235, 235, 245, 0.16) !important;
            }
            details[data-mailingo-quote] > summary:hover {
                color: rgba(255, 255, 255, 0.92) !important;
            }
            details[data-mailingo-quote] > summary:hover::before,
            details[data-mailingo-quote] > summary:hover::after {
                background: rgba(235, 235, 245, 0.30) !important;
            }
        }
        `;
        (document.head || body).appendChild(style);

        function wireAnimation(details, summary, wrap, inner) {
            let rafId = null;
            let fallbackTimer = null;
            const cancel = () => {
                if (rafId !== null) {
                    cancelAnimationFrame(rafId);
                    rafId = null;
                }
                if (fallbackTimer !== null) {
                    clearTimeout(fallbackTimer);
                    fallbackTimer = null;
                }
            };
            const clearInlineStyles = () => {
                wrap.style.height = '';
                wrap.style.overflow = '';
                wrap.style.opacity = '';
                inner.style.transform = '';
            };

            const animateFrame = (duration, onStep, onDone) => {
                if (duration <= 0) {
                    onStep(1);
                    onDone();
                    return;
                }
                const start = performance.now();
                const finish = () => {
                    cancel();
                    onStep(1);
                    onDone();
                };
                const tick = (now) => {
                    const progress = Math.min(1, (now - start) / duration);
                    const eased = easeOutCubic(progress);
                    onStep(eased);
                    if (progress < 1) {
                        rafId = requestAnimationFrame(tick);
                    } else {
                        cancel();
                        onDone();
                    }
                };
                rafId = requestAnimationFrame(tick);
                // 窗口切入后台或无头环境下 WebKit 会暂停 rAF，兜底收尾避免状态卡死在 closing
                fallbackTimer = setTimeout(finish, duration + 80);
            };

            summary.addEventListener('click', (event) => {
                event.preventDefault();
                const isEffectivelyOpen = details.open && !details.dataset.closing;

                if (!isEffectivelyOpen) {
                    // Expand smoothly with rAF-driven height, opacity, and subtle lift.
                    cancel();
                    const fromHeight = details.dataset.closing ? wrap.getBoundingClientRect().height : 0;
                    const fromOpacity = details.dataset.closing ? (parseFloat(getComputedStyle(wrap).opacity) || 0) : 0;
                    delete details.dataset.closing;
                    details.open = true;

                    if (DURATION === 0) {
                        clearInlineStyles();
                        return;
                    }

                    wrap.style.overflow = 'hidden';
                    wrap.style.height = 'auto';
                    const targetHeight = wrap.scrollHeight;
                    wrap.style.height = fromHeight + 'px';
                    wrap.style.opacity = String(fromOpacity);
                    inner.style.transform = 'translateY(-6px)';

                    animateFrame(
                        DURATION,
                        (eased) => {
                            const h = fromHeight + (targetHeight - fromHeight) * eased;
                            wrap.style.height = h + 'px';
                            wrap.style.opacity = String(fromOpacity + (1 - fromOpacity) * Math.min(1, eased * 1.15));
                            inner.style.transform = `translateY(${(-6 * (1 - eased)).toFixed(2)}px)`;
                        },
                        () => {
                            if (!details.dataset.closing && details.open) {
                                clearInlineStyles();
                            }
                        }
                    );
                } else {
                    // Collapse smoothly while interpolating scrollY in lockstep with height
                    // so the viewport never hits the shrinking scrollHeight wall and flashes to top.
                    cancel();
                    details.dataset.closing = '1';

                    if (DURATION === 0) {
                        delete details.dataset.closing;
                        details.open = false;
                        clearInlineStyles();
                        return;
                    }

                    const startHeight = wrap.getBoundingClientRect().height;
                    const startScrollY = window.scrollY;
                    const startScrollX = window.scrollX;
                    const summaryTop = summary.getBoundingClientRect().top;
                    const docHeightBefore = document.documentElement.scrollHeight;
                    const maxScrollAfter = Math.max(0, (docHeightBefore - startHeight) - window.innerHeight);
                    const desiredScrollY = summaryTop < 16
                        ? Math.max(0, startScrollY + summaryTop - 24)
                        : startScrollY;
                    const targetScrollY = Math.min(desiredScrollY, maxScrollAfter);

                    wrap.style.overflow = 'hidden';
                    wrap.style.height = startHeight + 'px';
                    wrap.style.opacity = '1';
                    inner.style.transform = 'translateY(0px)';

                    animateFrame(
                        DURATION,
                        (eased) => {
                            const h = startHeight * (1 - eased);
                            wrap.style.height = h + 'px';
                            wrap.style.opacity = String(Math.max(0, 1 - eased * 1.25));
                            inner.style.transform = `translateY(${(-4 * eased).toFixed(2)}px)`;
                            if (Math.abs(targetScrollY - startScrollY) > 0.5) {
                                const curY = startScrollY + (targetScrollY - startScrollY) * eased;
                                window.scrollTo(startScrollX, curY);
                            }
                        },
                        () => {
                            if (details.dataset.closing) {
                                delete details.dataset.closing;
                                details.open = false;
                                clearInlineStyles();
                                if (Math.abs(targetScrollY - startScrollY) > 0.5) {
                                    window.scrollTo(startScrollX, targetScrollY);
                                }
                            }
                        }
                    );
                }
            });
        }

        function fold(range) {
            const content = range.extractContents();
            const details = document.createElement('details');
            const id = String(nextID++);
            details.dataset.mailingoQuote = id;
            details.open = opened.has(id);
            const summary = document.createElement('summary');
            const label = document.createElement('span');
            label.className = 'mailingo-quote-label';
            const chevronNS = 'http://www.w3.org/2000/svg';
            const chevron = document.createElementNS(chevronNS, 'svg');
            chevron.setAttribute('class', 'mailingo-quote-chevron');
            chevron.setAttribute('viewBox', '0 0 12 12');
            chevron.setAttribute('fill', 'none');
            chevron.setAttribute('aria-hidden', 'true');
            const path = document.createElementNS(chevronNS, 'path');
            path.setAttribute('d', 'M2.75 4.5L6 7.75L9.25 4.5');
            path.setAttribute('stroke', 'currentColor');
            path.setAttribute('stroke-width', '1.35');
            path.setAttribute('stroke-linecap', 'round');
            path.setAttribute('stroke-linejoin', 'round');
            chevron.appendChild(path);
            const closed = document.createElement('span');
            closed.className = 'mailingo-quote-closed';
            closed.textContent = '展开历史邮件';
            const open = document.createElement('span');
            open.className = 'mailingo-quote-open';
            open.textContent = '收起历史邮件';
            label.append(closed, open, chevron);
            summary.appendChild(label);

            const wrap = document.createElement('div');
            wrap.className = 'mailingo-quote-body';
            const inner = document.createElement('div');
            inner.className = 'mailingo-quote-inner';
            inner.appendChild(content);
            wrap.appendChild(inner);

            details.append(summary, wrap);
            wireAnimation(details, summary, wrap, inner);
            range.insertNode(details);
        }
        function previousContent(node) {
            let previous = node.previousSibling;
            while (previous && previous.nodeType === Node.TEXT_NODE && !previous.textContent.trim()) previous = previous.previousSibling;
            return previous;
        }
        // Fold outer containers only: nested history becomes one disclosure.
        const containers = Array.from(body.querySelectorAll(quoteSelector)).filter(node => !node.parentElement?.closest(quoteSelector));
        for (const node of containers) {
            if (!node.isConnected || node.closest('details[data-mailingo-quote]')) continue;
            if (outlookDivider && (outlookDivider.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
            let start = node;
            let end = node;
            // Plain fallback marks quote lines with spans separated by <br>.
            // Combine adjacent quote lines, while leaving inline replies visible.
            if (node.tagName === 'SPAN') {
                let cursor = node.nextSibling;
                while (cursor) {
                    if ((cursor.nodeType === Node.TEXT_NODE && !cursor.textContent.trim()) || cursor.nodeName === 'BR') {
                        // Keep traversing whitespace and line breaks between quote lines.
                    } else if (cursor.nodeType === Node.ELEMENT_NODE && cursor.matches(quoteSelector)) {
                        end = cursor;
                    } else break;
                    cursor = cursor.nextSibling;
                }
            }
            const previous = previousContent(node);
            if (previous && attribution(previous.textContent)) start = previous;
            const range = document.createRange();
            range.setStartBefore(start);
            range.setEndAfter(end);
            fold(range);
        }
        // Outlook's history extends beyond the header container across siblings.
        const tail = outlookDivider || Array.from(body.querySelectorAll(tailSelector)).find(node => !node.closest('details[data-mailingo-quote]'));
        if (tail) {
            const range = document.createRange();
            range.setStartBefore(tail);
            const attachments = body.querySelector(':scope > .mailingo-attachments');
            if (outlookDivider && attachments && (tail.compareDocumentPosition(attachments) & Node.DOCUMENT_POSITION_FOLLOWING)) {
                range.setEndBefore(attachments);
            } else {
                range.setEnd(body, body.childNodes.length);
            }
            fold(range);
        } else if (!containers.length) {
            // Unstructured HTML / <pre> reply separators: match whole lines only.
            const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
            let node;
            while ((node = walker.nextNode())) {
                if (node.parentElement.closest('script,style,summary,details[data-mailingo-quote]')) continue;
                const lines = node.textContent.split('\n');
                let offset = 0;
                let found = false;
                for (const line of lines) {
                    if (attribution(line)) {
                        const range = document.createRange();
                        range.setStart(node, offset);
                        range.setEnd(body, body.childNodes.length);
                        fold(range);
                        found = true;
                        break;
                    }
                    offset += line.length + 1;
                }
                if (found) break;
            }
        }
        return nextID;
    }
    """#
}
