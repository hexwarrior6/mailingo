import Foundation

/// 注入到 `WKWebView` 顶部的 Apple Mail 风格邮件头（Shadow DOM 完全隔离）。
///
/// 之所以放进 WebView 而不是用 SwiftUI 固定在上方：
/// 长邮件向下滚动时，邮件头（头像、发件人、标题、收件人、时间、`详细信息` 与分隔线）
/// 必须和正文一起以原生 120Hz 顺滑滚走，就像 Apple Mail 一样。
///
/// 所有样式均封装在 Shadow DOM 内：不会污染邮件 HTML，也不受邮件自身 CSS 影响，
/// 并且仅作用于 WebView 渲染副本，完全不触碰原始 MIME、缓存或保真校验。
enum MailHeaderInjector {

    struct Payload: Codable, Equatable {
        var initials: String
        var senderName: String
        var senderAddress: String
        var rawFrom: String
        var subject: String
        var subjectLineLimit: Int
        var recipientSummary: String
        var rawTo: String
        var rawCc: String
        var dateDisplay: String
        var dateDetail: String
        var paneTag: String
        var isTranslating: Bool
        var showsDiagnostics: Bool
        var diagnosticSubtitle: String
        var accentHex: String?
        var messageID: String?
    }

    static func script(payload: Payload) -> String {
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return "(" + implementation + ")(" + json + ")"
    }

    static func updateScript(payload: Payload) -> String {
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return "if (window.__mailingoUpdateHeader) { window.__mailingoUpdateHeader(" + json + "); }"
    }

    private static let implementation = #"""
    (initialPayload) => {
        const body = document.body;
        if (!body) return;

        const HOST_ID = 'mailingo-mail-header-host';
        const existingHosts = body.querySelectorAll('#' + HOST_ID + ', [data-mailingo-ui="header"]');
        if (existingHosts.length > 1) {
            for (let i = 1; i < existingHosts.length; i++) existingHosts[i].remove();
        }
        let host = existingHosts[0] || null;
        if (host) {
            if (host.__mailingoSyncMargins) {
                host.__mailingoSyncMargins();
            }
            if (host.__mailingoRender) {
                host.__mailingoRender(initialPayload, true);
                return;
            }
            host.remove();
            host = null;
        }

        // 使用自定义元素标签而非 <div>，避免被 EmailResponsiveLayout.css 的
        // `div { max-width: 100% !important; }` 截断（否则负 margin 抵消 body 留白后右侧会短 48px）。
        host = document.createElement('mailingo-header');
        host.id = HOST_ID;
        host.setAttribute('data-mailingo-ui', 'header');
        host.style.setProperty('display', 'block', 'important');
        host.style.setProperty('width', 'auto', 'important');
        host.style.setProperty('max-width', 'none', 'important');
        host.style.setProperty('box-sizing', 'border-box', 'important');

        const isDistinctBackground = (el) => {
            if (!el || el.nodeType !== 1) return false;
            const cs = window.getComputedStyle(el);
            if (cs.backgroundImage && cs.backgroundImage !== 'none') return true;
            const bg = cs.backgroundColor || '';
            const m = bg.match(/rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/);
            if (!m) return false;
            const r = parseFloat(m[1]), g = parseFloat(m[2]), b = parseFloat(m[3]);
            const a = m[4] === undefined ? 1 : parseFloat(m[4]);
            if (a < 0.05) return false;
            // 纯白/近白与卡片底色融为一体，不视为需要贴边的画报背景。
            return !(r >= 250 && g >= 250 && b >= 250);
        };

        const hasInnerHorizontalSpacing = (container, containerRect) => {
            const cs = window.getComputedStyle(container);
            const pl = parseFloat(cs.paddingLeft) || 0;
            const pr = parseFloat(cs.paddingRight) || 0;
            if (pl >= 8 && pr >= 8) return true;

            const candidates = container.querySelectorAll('table, div, td');
            const limit = Math.min(candidates.length, 40);
            for (let i = 0; i < limit; i++) {
                const child = candidates[i];
                const cr = child.getBoundingClientRect();
                if (cr.height < 40 || cr.width < 120) continue;
                const leftGap = cr.left - containerRect.left;
                const rightGap = containerRect.right - cr.right;
                if (leftGap >= 8 && rightGap >= 8 && cr.width >= containerRect.width * 0.35) {
                    return true;
                }
                if ((child.tagName === 'TD' || child.tagName === 'DIV') && cr.width >= containerRect.width * 0.7) {
                    const ccs = window.getComputedStyle(child);
                    if ((parseFloat(ccs.paddingLeft) || 0) >= 8 && (parseFloat(ccs.paddingRight) || 0) >= 8) {
                        return true;
                    }
                }
            }
            return false;
        };

        const isEmptySpacer = (el) => {
            if (!el || el.nodeType !== 1) return true;
            if (el.tagName === 'HR' || el.tagName === 'IMG' || el.tagName === 'TABLE' || el.tagName === 'SVG' || el.tagName === 'CANVAS' || el.tagName === 'VIDEO') return false;
            if (el.querySelector('img, svg, canvas, video, table, hr')) return false;
            return (el.textContent || '').replace(/[\s\u00a0]/g, '').length === 0;
        };

        const ignoredTags = new Set(['SCRIPT', 'STYLE', 'META', 'LINK', 'TITLE', 'NOSCRIPT']);

        const findBackgroundWrapper = (el, elRect) => {
            if (isDistinctBackground(el)) return el;
            // 兼容 Word/Outlook 多层包装（如 div.WordSection1 > div[align=center] > table > td）
            // 以及末尾自带的空 <p>&nbsp;</p> 占位段落。
            let cur = el;
            for (let depth = 0; depth < 6; depth++) {
                if (cur.tagName === 'TABLE') {
                    const cells = cur.querySelectorAll(':scope > tbody > tr > td, :scope > tr > td');
                    if (cells.length !== 1) break;
                    cur = cells[0];
                } else {
                    const sigChildren = [];
                    for (const c of cur.children) {
                        if (ignoredTags.has(c.tagName) || isEmptySpacer(c)) continue;
                        sigChildren.push(c);
                    }
                    if (sigChildren.length !== 1) break;
                    cur = sigChildren[0];
                }
                const nr = cur.getBoundingClientRect();
                if (nr.width < elRect.width * 0.85 || nr.height < elRect.height * 0.85) break;
                if (isDistinctBackground(cur)) return cur;
            }
            return null;
        };

        const detectFlushPoster = () => {
            const marginStyle = document.getElementById('mailingo-reading-margin');
            if (!marginStyle) return null;
            if (marginStyle.getAttribute('data-mailingo-flush') === '1') return { alreadyFlush: true };

            const bodyCS = window.getComputedStyle(body);
            const mt = parseFloat(bodyCS.marginTop) || 0;
            const mr = parseFloat(bodyCS.marginRight) || 0;
            const mb = parseFloat(bodyCS.marginBottom) || 0;
            const ml = parseFloat(bodyCS.marginLeft) || 0;
            // 仅在仍生效的默认阅读留白上调整，绝不覆盖发件人自带的 body margin。
            if (mt !== 18 || mr !== 24 || mb !== 24 || ml !== 24) return null;

            const bodyRect = body.getBoundingClientRect();
            if (bodyRect.width < 200) return null;

            // body 顶层若直接存在非空文本节点，视为普通文字邮件，保留 24px 留白。
            for (const node of body.childNodes) {
                if (node.nodeType === 3 && node.textContent.replace(/[\s\u00a0]/g, '').length > 0) return null;
            }

            const containerTags = new Set(['TABLE', 'DIV', 'CENTER', 'MAIN', 'SECTION', 'HEADER', 'FOOTER']);
            const blocks = [];
            for (const el of body.children) {
                if (el === host || el.getAttribute('data-mailingo-ui') === 'header') continue;
                if (ignoredTags.has(el.tagName) || isEmptySpacer(el)) continue;
                const r = el.getBoundingClientRect();
                if (r.width <= 4 && r.height <= 4) continue;
                if (r.height <= 0 || r.width <= 0) continue;
                blocks.push({ el, rect: r });
            }
            if (blocks.length === 0) return null;

            const first = blocks[0];
            if (!containerTags.has(first.el.tagName)) return null;

            const totalHeight = blocks.reduce((sum, b) => sum + b.rect.height, 0);
            if (totalHeight < 120) return null;
            if (first.rect.width < bodyRect.width * 0.90) return null;
            if (first.rect.height < totalHeight * 0.85) return null;

            const bgEl = findBackgroundWrapper(first.el, first.rect);
            if (!bgEl) return null;

            const bgRect = bgEl.getBoundingClientRect();
            if (!hasInnerHorizontalSpacing(bgEl, bgRect)) return null;

            return {
                alreadyFlush: false,
                trailing: blocks.slice(1).map((b) => b.el)
            };
        };

        const applyReadingLayout = () => {
            const marginStyle = document.getElementById('mailingo-reading-margin');
            if (marginStyle && marginStyle.getAttribute('data-mailingo-flush') !== '1') {
                const match = detectFlushPoster();
                if (match && !match.alreadyFlush) {
                    marginStyle.setAttribute('data-mailingo-flush', '1');
                    marginStyle.textContent = 'body { margin: 0; }';
                    // 若画报主容器外还跟有免责声明 / 分隔线，保留它们 24px 的左右呼吸间距。
                    for (const el of match.trailing) {
                        const cs = window.getComputedStyle(el);
                        if ((parseFloat(cs.marginLeft) || 0) === 0 && (parseFloat(cs.paddingLeft) || 0) === 0) {
                            el.style.marginLeft = '24px';
                        }
                        if ((parseFloat(cs.marginRight) || 0) === 0 && (parseFloat(cs.paddingRight) || 0) === 0) {
                            el.style.marginRight = '24px';
                        }
                    }
                }
            }
            syncHostMargins();
        };
        const syncHostMargins = () => {
            const cs = window.getComputedStyle(body);
            const ml = parseFloat(cs.marginLeft) || 0;
            const mr = parseFloat(cs.marginRight) || 0;
            const mt = parseFloat(cs.marginTop) || 0;
            if (ml > 0 || mr > 0) {
                host.style.marginLeft = (-ml) + 'px';
                host.style.marginRight = (-mr) + 'px';
                host.style.marginTop = (-mt) + 'px';
                host.style.marginBottom = '18px';
            } else {
                host.style.marginLeft = '0px';
                host.style.marginRight = '0px';
                host.style.marginTop = '0px';
                host.style.marginBottom = '0px';
            }
        };

        const shadow = host.attachShadow({ mode: 'open' });
        const style = document.createElement('style');
        style.textContent = `
        :host {
            all: initial;
            display: block;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            color: #1d1d1f;
            background: #ffffff;
            -webkit-font-smoothing: antialiased;
        }
        .header-wrap {
            padding: 18px 24px 0;
            box-sizing: border-box;
        }
        .row {
            display: flex;
            align-items: flex-start;
            gap: 12px;
        }
        .avatar {
            width: 38px;
            height: 38px;
            border-radius: 50%;
            background: rgba(142, 142, 147, 0.72);
            color: #ffffff;
            display: flex;
            align-items: center;
            justify-content: center;
            font-size: 15px;
            font-weight: 500;
            flex-shrink: 0;
            margin-top: 1px;
            user-select: none;
            -webkit-user-select: none;
        }
        .middle {
            flex: 1 1 auto;
            min-width: 0;
            display: flex;
            flex-direction: column;
            gap: 2px;
        }
        .sender {
            font-size: 13.5px;
            font-weight: 600;
            line-height: 1.3;
            color: #1d1d1f;
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }
        .subject {
            font-size: 13px;
            font-weight: 400;
            line-height: 1.35;
            color: #1d1d1f;
            overflow: hidden;
            display: -webkit-box;
            -webkit-box-orient: vertical;
            text-overflow: ellipsis;
            transition: opacity 0.2s ease;
        }
        .third {
            font-size: 12px;
            line-height: 1.3;
            color: rgba(60, 60, 67, 0.62);
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
            min-height: 15.6px;
        }
        .right {
            flex: 0 0 auto;
            display: flex;
            flex-direction: column;
            align-items: flex-end;
            gap: 2px;
            text-align: right;
            white-space: nowrap;
        }
        .date {
            font-size: 12px;
            line-height: 1.3;
            color: rgba(60, 60, 67, 0.62);
            font-variant-numeric: tabular-nums;
            min-height: 15.6px;
        }
        .meta-line {
            display: inline-flex;
            align-items: center;
            gap: 5px;
            font-size: 11px;
            line-height: 1.35;
            color: rgba(60, 60, 67, 0.44);
            min-height: 15px;
        }
        .spinner {
            width: 10px;
            height: 10px;
            border: 1.5px solid rgba(60, 60, 67, 0.20);
            border-top-color: rgba(60, 60, 67, 0.68);
            border-radius: 50%;
            animation: mailingo-spin 0.7s linear infinite;
            display: none;
        }
        .spinner.active { display: inline-block; }
        @keyframes mailingo-spin {
            to { transform: rotate(360deg); }
        }
        .details-btn {
            appearance: none;
            -webkit-appearance: none;
            background: transparent;
            border: 0;
            padding: 0;
            margin: 0;
            font: 400 12px/1.3 -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
            color: #007aff;
            cursor: pointer;
            transition: opacity 0.14s ease;
        }
        .details-btn:hover { opacity: 0.75; }
        .details-btn:focus-visible {
            outline: 2px solid #007aff;
            outline-offset: 2px;
            border-radius: 3px;
        }
        .details-panel {
            display: grid;
            grid-template-rows: 0fr;
            opacity: 0;
            transition: grid-template-rows 0.24s cubic-bezier(0.22, 1, 0.36, 1),
                        opacity 0.20s ease,
                        margin-top 0.24s cubic-bezier(0.22, 1, 0.36, 1);
            margin-top: 0;
        }
        .details-panel.open {
            grid-template-rows: 1fr;
            opacity: 1;
            margin-top: 10px;
        }
        .details-inner {
            overflow: hidden;
        }
        .details-card {
            background: rgba(120, 120, 128, 0.06);
            border-radius: 8px;
            padding: 10px 12px;
            display: flex;
            flex-direction: column;
            gap: 5px;
            font-size: 11.5px;
            line-height: 1.4;
        }
        .detail-row {
            display: flex;
            gap: 8px;
            align-items: flex-start;
        }
        .detail-label {
            flex: 0 0 46px;
            text-align: right;
            color: rgba(60, 60, 67, 0.56);
            user-select: none;
            -webkit-user-select: none;
        }
        .detail-val {
            flex: 1 1 auto;
            min-width: 0;
            color: #1d1d1f;
            word-break: break-word;
            user-select: text;
            -webkit-user-select: text;
        }
        .detail-val.mono {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 11px;
        }
        .divider {
            height: 1px;
            margin-top: 14px;
            background: rgba(60, 60, 67, 0.14);
        }
        @media (prefers-reduced-motion: reduce) {
            .details-panel, .subject, .spinner { transition: none; animation: none; }
        }
        @media (prefers-color-scheme: dark) {
            :host {
                color: rgba(255, 255, 255, 0.90);
                background: transparent;
            }
            .avatar { background: rgba(142, 142, 147, 0.55); }
            .sender, .subject, .detail-val { color: rgba(255, 255, 255, 0.90); }
            .third, .date, .detail-label { color: rgba(235, 235, 245, 0.58); }
            .meta-line { color: rgba(235, 235, 245, 0.42); }
            .details-card { background: rgba(120, 120, 128, 0.18); }
            .divider { background: rgba(235, 235, 245, 0.16); }
            .details-btn { color: #0a84ff; }
            .spinner {
                border-color: rgba(235, 235, 245, 0.22);
                border-top-color: rgba(235, 235, 245, 0.78);
            }
        }
        `;

        const wrap = document.createElement('div');
        wrap.className = 'header-wrap';

        const row = document.createElement('div');
        row.className = 'row';

        const avatar = document.createElement('div');
        avatar.className = 'avatar';

        const middle = document.createElement('div');
        middle.className = 'middle';
        const senderEl = document.createElement('div');
        senderEl.className = 'sender';
        const subjectEl = document.createElement('div');
        subjectEl.className = 'subject';
        const thirdEl = document.createElement('div');
        thirdEl.className = 'third';
        middle.append(senderEl, subjectEl, thirdEl);

        const right = document.createElement('div');
        right.className = 'right';
        const dateEl = document.createElement('div');
        dateEl.className = 'date';
        const metaLine = document.createElement('div');
        metaLine.className = 'meta-line';
        const spinner = document.createElement('span');
        spinner.className = 'spinner';
        const badgeEl = document.createElement('span');
        metaLine.append(spinner, badgeEl);
        const detailsBtn = document.createElement('button');
        detailsBtn.type = 'button';
        detailsBtn.className = 'details-btn';
        detailsBtn.textContent = '详细信息';
        detailsBtn.setAttribute('aria-expanded', 'false');
        right.append(dateEl, metaLine, detailsBtn);

        row.append(avatar, middle, right);

        const detailsPanel = document.createElement('div');
        detailsPanel.className = 'details-panel';
        const detailsInner = document.createElement('div');
        detailsInner.className = 'details-inner';
        const detailsCard = document.createElement('div');
        detailsCard.className = 'details-card';
        detailsInner.appendChild(detailsCard);
        detailsPanel.appendChild(detailsInner);

        const divider = document.createElement('div');
        divider.className = 'divider';

        wrap.append(row, detailsPanel, divider);
        shadow.append(style, wrap);

        let isOpen = false;
        detailsBtn.addEventListener('click', () => {
            isOpen = !isOpen;
            detailsPanel.classList.toggle('open', isOpen);
            detailsBtn.textContent = isOpen ? '收起信息' : '详细信息';
            detailsBtn.setAttribute('aria-expanded', isOpen ? 'true' : 'false');
        });

        const addDetailRow = (label, value, isMono) => {
            if (!value) return;
            const r = document.createElement('div');
            r.className = 'detail-row';
            const l = document.createElement('div');
            l.className = 'detail-label';
            l.textContent = label;
            const v = document.createElement('div');
            v.className = isMono ? 'detail-val mono' : 'detail-val';
            v.textContent = value;
            r.append(l, v);
            detailsCard.appendChild(r);
        };

        let lastSubject = null;
        const render = (p, animateSubjectChange) => {
            avatar.textContent = p.initials || '?';
            const displaySender = p.senderName || p.senderAddress || '未知发件人';
            senderEl.textContent = displaySender;
            senderEl.title = p.rawFrom || displaySender;

            const nextSubject = p.subject || '(无主题)';
            subjectEl.style.webkitLineClamp = String(Math.max(1, p.subjectLineLimit || 2));
            subjectEl.title = nextSubject;
            if (animateSubjectChange && lastSubject !== null && lastSubject !== nextSubject) {
                subjectEl.style.opacity = '0.25';
                requestAnimationFrame(() => {
                    subjectEl.textContent = nextSubject;
                    requestAnimationFrame(() => {
                        subjectEl.style.opacity = '1';
                    });
                });
            } else {
                subjectEl.textContent = nextSubject;
            }
            lastSubject = nextSubject;

            if (p.recipientSummary) {
                thirdEl.textContent = '收件人：' + p.recipientSummary;
                thirdEl.title = p.rawTo || p.recipientSummary;
            } else if (p.senderAddress && p.senderAddress !== displaySender) {
                thirdEl.textContent = p.senderAddress;
                thirdEl.title = p.senderAddress;
            } else {
                thirdEl.textContent = '';
                thirdEl.title = '';
            }

            dateEl.textContent = p.dateDisplay || '';
            spinner.classList.toggle('active', !!p.isTranslating);

            let badgeText = p.paneTag || '';
            if (p.showsDiagnostics && p.diagnosticSubtitle) {
                badgeText = badgeText ? (badgeText + ' · ' + p.diagnosticSubtitle) : p.diagnosticSubtitle;
            }
            badgeEl.textContent = badgeText;

            detailsCard.innerHTML = '';
            addDetailRow('发件人', p.rawFrom, false);
            addDetailRow('收件人', p.rawTo, false);
            addDetailRow('抄送', p.rawCc, false);
            addDetailRow('日期', p.dateDetail, false);
            if (p.showsDiagnostics && p.messageID) {
                addDetailRow('消息 ID', p.messageID, true);
            }
            const hasDetails = detailsCard.children.length > 0;
            detailsBtn.style.visibility = hasDetails ? 'visible' : 'hidden';

            if (p.showsDiagnostics && p.accentHex) {
                divider.style.background = p.accentHex;
            } else {
                divider.style.background = '';
            }
        };

        host.__mailingoRender = render;
        host.__mailingoSyncMargins = applyReadingLayout;
        window.__mailingoUpdateHeader = (p) => render(p, true);

        body.insertBefore(host, body.firstChild);
        applyReadingLayout();
        render(initialPayload, false);
    }
    """#
}
