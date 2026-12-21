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

        // 对齐邮件头与正文的左右边缘：
        // 若 body 自带 18px/24px 默认阅读边距，让 header host 反向抵消以贴齐视口边缘，
        // 其内部仍用 24px padding，于是头像/分隔线/正文左边缘像素级齐平。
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
        window.__mailingoUpdateHeader = (p) => render(p, true);

        body.insertBefore(host, body.firstChild);
        syncHostMargins();
        render(initialPayload, false);
    }
    """#
}
