import EmailCore
import Foundation

/// 注入到 `WKWebView` 的图片翻译悬浮胶囊（Shadow DOM 完全隔离、零 DOM 入侵）。
///
/// 相比早期的正则包裹 `<span>` 方案：
/// - 绝不改动邮件原本的 `<img>` / `<a>` / `<table>` DOM 结构，彻底消除角标飘移与排版破坏；
/// - 基于 WebKit 真实渲染结果（`getBoundingClientRect`、`naturalWidth/Height`、`getComputedStyle`）
///   过滤掉 `display:none`、追踪像素、破图、社媒小图标以及窄长商标；
/// - 未翻译图片平时 0 浮层，仅鼠标悬停在合规大图上时在右下角淡入固定宽度（68×24）深色毛玻璃胶囊；
/// - 翻译中常驻扫描光束动画；已翻译时缩为紧凑 18×18 低透明绿勾圆标，悬停时平滑展开至 68×24「看原图」；
/// - 翻译完成（左→右）与切回原图（右→左）均原位替换 `img.src` 并伴随羽化高光扫掠揭晓，无需整页重载。
enum ImageTranslationBadgeInjector {

    static let actionMessageName = "mailingoImageAction"

    struct Payload: Codable, Equatable {
        /// 图源键 → 状态（`"translate"` / `"busy"` / `"restore"`）。
        var badges: [String: String]
        /// 图源键 → 译文图自定义 scheme URL（`mailingo-imgout://...`），仅对需要切换译文图的键提供。
        var outputURLs: [String: String]

        static func make(from badges: [String: ImageTranslationOverlay.Badge]) -> Payload {
            var badgeStates: [String: String] = [:]
            var outputs: [String: String] = [:]
            badgeStates.reserveCapacity(badges.count)
            for (key, badge) in badges {
                switch badge {
                case .translate:
                    badgeStates[key] = "translate"
                case .busy:
                    badgeStates[key] = "busy"
                case .restore:
                    badgeStates[key] = "restore"
                    outputs[key] = ImageTranslationOverlay.outputURLString(forKey: key)
                }
            }
            return Payload(badges: badgeStates, outputURLs: outputs)
        }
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
        return "if (window.__mailingoUpdateImageBadges) { window.__mailingoUpdateImageBadges(" + json + "); } else { (" + implementation + ")(" + json + "); }"
    }

    static let removeScript = """
    (() => {
        if (window.__mailingoDestroyImageBadges) {
            window.__mailingoDestroyImageBadges();
        }
    })();
    """

    private static let implementation = #"""
    (initialPayload) => {
        const body = document.body;
        if (!body) return;

        const HOST_ID = 'mailingo-img-overlay-host';
        const ACTION_HANDLER = 'mailingoImageAction';
        const MIN_RENDER_WIDTH = 160;
        const MIN_RENDER_HEIGHT = 100;
        const MIN_NATURAL_WIDTH = 120;
        const MIN_NATURAL_HEIGHT = 80;
        const MAX_BANNER_RATIO = 3.2;
        const MAX_BANNER_HEIGHT = 130;
        const INSET = 6;

        if (window.__mailingoUpdateImageBadges && document.getElementById(HOST_ID)) {
            window.__mailingoUpdateImageBadges(initialPayload);
            return;
        }

        if (window.__mailingoDestroyImageBadges) {
            window.__mailingoDestroyImageBadges();
        }

        const host = document.createElement('mailingo-img-overlay');
        host.id = HOST_ID;
        host.setAttribute('data-mailingo-ui', 'img-overlay');
        host.style.setProperty('position', 'fixed', 'important');
        host.style.setProperty('inset', '0', 'important');
        host.style.setProperty('width', '100%', 'important');
        host.style.setProperty('height', '100%', 'important');
        host.style.setProperty('max-width', 'none', 'important');
        host.style.setProperty('margin', '0', 'important');
        host.style.setProperty('padding', '0', 'important');
        host.style.setProperty('border', '0', 'important');
        host.style.setProperty('background', 'transparent', 'important');
        host.style.setProperty('pointer-events', 'none', 'important');
        host.style.setProperty('z-index', '2147483640', 'important');
        host.style.setProperty('overflow', 'hidden', 'important');

        const shadow = host.attachShadow({ mode: 'open' });
        const style = document.createElement('style');
        style.textContent = `
        :host {
            all: initial;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
            -webkit-font-smoothing: antialiased;
        }
        .layer {
            position: fixed;
            inset: 0;
            pointer-events: none;
            overflow: hidden;
        }
        .cap {
            position: fixed;
            z-index: 2;
            display: inline-flex;
            align-items: center;
            justify-content: center;
            height: 24px;
            width: 68px;
            padding: 0 7px;
            box-sizing: border-box;
            border-radius: 999px;
            border: 0.5px solid rgba(255, 255, 255, 0.22);
            background: rgba(20, 21, 25, 0.76);
            color: rgba(255, 255, 255, 0.96);
            font: 500 10.5px/1 -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
            letter-spacing: 0.01em;
            box-shadow: 0 3px 10px rgba(0, 0, 0, 0.26), inset 0 0.5px 0 rgba(255, 255, 255, 0.14);
            -webkit-backdrop-filter: blur(16px) saturate(180%);
            backdrop-filter: blur(16px) saturate(180%);
            cursor: pointer;
            user-select: none;
            -webkit-user-select: none;
            white-space: nowrap;
            overflow: hidden;
            pointer-events: auto;
            transform: translate(-100%, -100%);
            transform-origin: 100% 100%;
            transition:
                width 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                height 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                padding 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                opacity 0.30s cubic-bezier(0.22, 1, 0.36, 1),
                transform 0.32s cubic-bezier(0.22, 1, 0.36, 1),
                background 0.26s ease,
                border-color 0.26s ease,
                box-shadow 0.26s ease;
        }
        .cap:hover {
            background: rgba(24, 25, 30, 0.90);
            border-color: rgba(255, 255, 255, 0.32);
            box-shadow: 0 5px 14px rgba(0, 0, 0, 0.32), inset 0 0.5px 0 rgba(255, 255, 255, 0.22);
        }
        .cap:active {
            transform: translate(-100%, -100%) scale(0.95);
        }
        .cap.hidden {
            opacity: 0;
            transform: translate(-100%, calc(-100% + 5px)) scale(0.95);
            pointer-events: none;
        }
        .cap.visible {
            opacity: 1;
            transform: translate(-100%, -100%) scale(1);
            pointer-events: auto;
        }
        .cap.compact {
            width: 18px;
            height: 18px;
            padding: 0;
            opacity: 0.62;
            background: rgba(20, 21, 25, 0.56);
            border-color: rgba(255, 255, 255, 0.20);
            box-shadow: 0 2px 6px rgba(0, 0, 0, 0.20), inset 0 0.5px 0 rgba(255, 255, 255, 0.12);
        }
        .cap.compact:hover,
        .cap.compact.expanded {
            width: 68px;
            height: 24px;
            padding: 0 7px;
            opacity: 1;
            background: rgba(22, 23, 28, 0.86);
            border-color: rgba(255, 255, 255, 0.30);
            box-shadow: 0 4px 14px rgba(0, 0, 0, 0.28), inset 0 0.5px 0 rgba(255, 255, 255, 0.20);
        }
        .icon-slot {
            position: relative;
            width: 12px;
            height: 12px;
            flex: 0 0 12px;
            display: inline-flex;
            align-items: center;
            justify-content: center;
            transition:
                width 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                height 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                flex-basis 0.38s cubic-bezier(0.22, 1, 0.36, 1);
        }
        .cap.compact .icon-slot {
            width: 10px;
            height: 10px;
            flex: 0 0 10px;
        }
        .cap.compact:hover .icon-slot,
        .cap.compact.expanded .icon-slot {
            width: 12px;
            height: 12px;
            flex: 0 0 12px;
        }
        .icon-slot svg {
            width: 100%;
            height: 100%;
            display: block;
            overflow: visible;
        }
        .icon-layer {
            position: absolute;
            inset: 0;
            display: inline-flex;
            align-items: center;
            justify-content: center;
            transition: opacity 0.28s ease, transform 0.38s cubic-bezier(0.22, 1, 0.36, 1);
        }
        .cap.compact .icon-check { opacity: 1; transform: scale(1) rotate(0deg); }
        .cap.compact .icon-undo  { opacity: 0; transform: scale(0.75) rotate(35deg); }
        .cap.compact:hover .icon-check,
        .cap.compact.expanded .icon-check { opacity: 0; transform: scale(0.75) rotate(-25deg); }
        .cap.compact:hover .icon-undo,
        .cap.compact.expanded .icon-undo  { opacity: 1; transform: scale(1) rotate(0deg); }

        .label {
            display: inline-block;
            overflow: hidden;
            margin-left: 4px;
            max-width: 40px;
            opacity: 1;
            transition:
                max-width 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                margin-left 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                opacity 0.26s ease 0.05s;
        }
        .cap.compact .label {
            max-width: 0;
            margin-left: 0;
            opacity: 0;
            transition:
                max-width 0.36s cubic-bezier(0.22, 1, 0.36, 1),
                margin-left 0.36s cubic-bezier(0.22, 1, 0.36, 1),
                opacity 0.18s ease 0s;
        }
        .cap.compact:hover .label,
        .cap.compact.expanded .label {
            max-width: 40px;
            margin-left: 4px;
            opacity: 1;
            transition:
                max-width 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                margin-left 0.38s cubic-bezier(0.22, 1, 0.36, 1),
                opacity 0.28s ease 0.06s;
        }

        @keyframes mailingo-scan {
            0%   { transform: translateY(0px); opacity: 0.28; }
            25%  { opacity: 1; }
            50%  { transform: translateY(8px); opacity: 1; }
            75%  { opacity: 1; }
            100% { transform: translateY(0px); opacity: 0.28; }
        }
        @keyframes mailingo-spark {
            0%, 100% { opacity: 0.48; transform: scale(0.88); }
            50%      { opacity: 1;    transform: scale(1.10); }
        }
        @keyframes mailingo-wipe-fwd {
            0%   { -webkit-mask-position: 90% 0%; mask-position: 90% 0%; }
            100% { -webkit-mask-position: 10% 0%; mask-position: 10% 0%; }
        }
        @keyframes mailingo-wipe-rev {
            0%   { -webkit-mask-position: 10% 0%; mask-position: 10% 0%; }
            100% { -webkit-mask-position: 90% 0%; mask-position: 90% 0%; }
        }
        @keyframes mailingo-beam-fwd {
            0%   { transform: translateX(-60%); opacity: 0; }
            14%  { opacity: 1; }
            84%  { opacity: 0.92; }
            100% { transform: translateX(-6.6667%); opacity: 0; }
        }
        @keyframes mailingo-beam-rev {
            0%   { transform: translateX(-6.6667%); opacity: 0; }
            14%  { opacity: 1; }
            84%  { opacity: 0.92; }
            100% { transform: translateX(-60%); opacity: 0; }
        }
        .anim-scan {
            animation: mailingo-scan 1.85s ease-in-out infinite;
        }
        .anim-spark {
            transform-origin: 12.5px 3.5px;
            animation: mailingo-spark 2.6s ease-in-out infinite;
        }
        .sweep-mask {
            position: fixed;
            pointer-events: none;
            overflow: hidden;
            z-index: 1;
        }
        .sweep-old {
            position: absolute;
            inset: 0;
            width: 100%;
            height: 100%;
            display: block;
            -webkit-mask-size: 300% 100%;
            mask-size: 300% 100%;
            -webkit-mask-repeat: no-repeat;
            mask-repeat: no-repeat;
        }
        .sweep-mask.forward .sweep-old {
            -webkit-mask-image: linear-gradient(102deg, transparent 0%, transparent 46.5%, #000 53.5%, #000 100%);
            mask-image: linear-gradient(102deg, transparent 0%, transparent 46.5%, #000 53.5%, #000 100%);
            -webkit-mask-position: 90% 0%;
            mask-position: 90% 0%;
        }
        .sweep-mask.reverse .sweep-old {
            -webkit-mask-image: linear-gradient(78deg, #000 0%, #000 46.5%, transparent 53.5%, transparent 100%);
            mask-image: linear-gradient(78deg, #000 0%, #000 46.5%, transparent 53.5%, transparent 100%);
            -webkit-mask-position: 10% 0%;
            mask-position: 10% 0%;
        }
        .sweep-mask.forward.running .sweep-old {
            animation: mailingo-wipe-fwd 1.05s cubic-bezier(0.4, 0, 0.2, 1) forwards;
        }
        .sweep-mask.reverse.running .sweep-old {
            animation: mailingo-wipe-rev 1.00s cubic-bezier(0.4, 0, 0.2, 1) forwards;
        }
        .sweep-beam {
            position: absolute;
            top: 0;
            bottom: 0;
            left: 0;
            width: 300%;
            opacity: 0;
            will-change: transform, opacity;
        }
        .sweep-mask.forward .sweep-beam {
            background: linear-gradient(
                102deg,
                rgba(255, 255, 255, 0) 42%,
                rgba(205, 232, 255, 0.18) 46.5%,
                rgba(255, 255, 255, 0.62) 50%,
                rgba(205, 232, 255, 0.18) 53.5%,
                rgba(255, 255, 255, 0) 58%
            );
            transform: translateX(-60%);
        }
        .sweep-mask.reverse .sweep-beam {
            background: linear-gradient(
                78deg,
                rgba(255, 255, 255, 0) 42%,
                rgba(255, 244, 230, 0.16) 46.5%,
                rgba(255, 255, 255, 0.56) 50%,
                rgba(255, 244, 230, 0.16) 53.5%,
                rgba(255, 255, 255, 0) 58%
            );
            transform: translateX(-6.6667%);
        }
        .sweep-mask.forward.running .sweep-beam {
            animation: mailingo-beam-fwd 1.05s cubic-bezier(0.4, 0, 0.2, 1) forwards;
        }
        .sweep-mask.reverse.running .sweep-beam {
            animation: mailingo-beam-rev 1.00s cubic-bezier(0.4, 0, 0.2, 1) forwards;
        }

        @media (prefers-reduced-motion: reduce) {
            .cap, .icon-slot, .icon-layer, .label { transition: none !important; }
            .anim-scan, .anim-spark, .sweep-old, .sweep-beam { animation: none !important; }
        }
        `;

        const layer = document.createElement('div');
        layer.className = 'layer';
        shadow.append(style, layer);
        body.appendChild(host);

        const SVG_FRAME_IDLE = '<svg viewBox="0 0 16 16" fill="none"><path d="M9.2 2.5H4.4A2.4 2.4 0 0 0 2 4.9V11.1A2.4 2.4 0 0 0 4.4 13.5H11.6A2.4 2.4 0 0 0 14 11.1V6.8" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"/><path d="M3.6 11.2L6.3 8.4L8.4 10.2L10.4 8.2L12.6 10.6" stroke="currentColor" stroke-width="1.25" stroke-linecap="round" stroke-linejoin="round" stroke-opacity="0.78"/><path class="anim-spark" d="M12.5 1.1L13.1 2.9L14.9 3.5L13.1 4.1L12.5 5.9L11.9 4.1L10.1 3.5L11.9 2.9Z" fill="#93c5fd"/></svg>';
        const SVG_FRAME_BUSY = '<svg viewBox="0 0 16 16" fill="none"><rect x="2" y="2.5" width="12" height="11" rx="2.4" stroke="currentColor" stroke-width="1.35" stroke-opacity="0.72"/><path d="M4.2 10.5L6.6 8.1L8.5 9.8L10.3 7.8L12 10.5" stroke="currentColor" stroke-width="1.2" stroke-linecap="round" stroke-linejoin="round" stroke-opacity="0.45"/><line class="anim-scan" x1="3.4" y1="4.0" x2="12.6" y2="4.0" stroke="#7dd3fc" stroke-width="1.6" stroke-linecap="round"/></svg>';
        const SVG_CHECK = '<svg viewBox="0 0 16 16" fill="none"><path d="M3.4 8.5L6.5 11.6L12.6 4.8" stroke="#5ef2a5" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"/></svg>';
        const SVG_UNDO = '<svg viewBox="0 0 16 16" fill="none"><path d="M4.2 6.2A4.6 4.6 0 1 1 3.7 9.8" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/><path d="M2.6 4.4V6.8H5.1" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/></svg>';

        let payload = initialPayload || { badges: {}, outputURLs: {} };
        let prevBadges = {};
        const pendingRevealKeys = new Set();
        const pendingRevertKeys = new Set();
        const activeSweeps = new Map(); // img -> mask element
        const originalSrcs = new WeakMap();
        const imgKeys = new WeakMap();
        const persistentPills = new Map(); // img -> { el, key, mode }
        let hoveredImg = null;
        let hoveredKey = null;
        let pointerOverHoverPill = false;
        let hideTimer = null;
        let rafPending = false;

        // Single shared hover pill for untranslated images
        const hoverPill = document.createElement('button');
        hoverPill.type = 'button';
        hoverPill.className = 'cap hidden';
        hoverPill.title = '翻译图片 / Translate image';
        hoverPill.setAttribute('aria-label', '翻译图片');
        hoverPill.innerHTML = '<span class="icon-slot">' + SVG_FRAME_IDLE + '</span><span class="label">译此图</span>';
        layer.appendChild(hoverPill);

        const triggerAction = (key) => {
            if (!key) return;
            const currentState = payload.badges && payload.badges[key];
            if (currentState === 'translate') {
                pendingRevealKeys.add(key);
                pendingRevertKeys.delete(key);
            } else if (currentState === 'restore') {
                pendingRevertKeys.add(key);
                pendingRevealKeys.delete(key);
            }
            try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[ACTION_HANDLER]) {
                    window.webkit.messageHandlers[ACTION_HANDLER].postMessage(key);
                }
            } catch (e) {}
        };

        hoverPill.addEventListener('mouseenter', () => {
            pointerOverHoverPill = true;
            if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
        });
        hoverPill.addEventListener('mouseleave', () => {
            pointerOverHoverPill = false;
            scheduleHideHoverPill();
        });
        hoverPill.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (hoveredKey) triggerAction(hoveredKey);
        });

        const decodeCID = (raw) => {
            try { return decodeURIComponent(raw); } catch (e) { return raw; }
        };

        const resolveImageKey = (img) => {
            if (imgKeys.has(img)) return imgKeys.get(img);
            const rawAttr = img.getAttribute('src') || '';
            const src = rawAttr || img.src || '';
            let key = null;
            if (src.startsWith('mailingo-cid://')) {
                key = decodeCID(src.slice('mailingo-cid://'.length));
            } else if (src.startsWith('mailingo-imgout://')) {
                key = decodeCID(src.slice('mailingo-imgout://'.length));
            } else if (/^https?:\/\//i.test(src)) {
                key = src;
            }
            if (key) {
                imgKeys.set(img, key);
                if (!originalSrcs.has(img) && !src.startsWith('mailingo-imgout://')) {
                    originalSrcs.set(img, src);
                }
            }
            return key;
        };

        const isVisibleAndLoaded = (img) => {
            if (!img || !img.isConnected) return false;
            if (img.closest('[data-mailingo-ui]')) return false;
            if (img.closest('details:not([open])')) return false;
            if (!img.complete || img.naturalWidth <= 0 || img.naturalHeight <= 0) return false;
            const cs = window.getComputedStyle(img);
            if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) <= 0.05) return false;
            const r = img.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
        };

        const isEligibleForHoverBadge = (img, key) => {
            if (!key) return false;
            const state = payload.badges && payload.badges[key];
            if (!state) return false;
            if (!isVisibleAndLoaded(img)) return false;
            // Busy or already translated images remain controllable regardless of thresholds
            if (state === 'busy' || state === 'restore') return true;
            if (img.naturalWidth < MIN_NATURAL_WIDTH || img.naturalHeight < MIN_NATURAL_HEIGHT) return false;
            const r = img.getBoundingClientRect();
            if (r.width < MIN_RENDER_WIDTH || r.height < MIN_RENDER_HEIGHT) return false;
            const ratio = r.width / r.height;
            if (ratio > MAX_BANNER_RATIO && r.height < MAX_BANNER_HEIGHT) return false;
            return true;
        };

        const positionPillForRect = (el, r) => {
            const x = r.right - INSET;
            const y = r.bottom - INSET;
            const inViewport =
                r.width >= 60 &&
                r.height >= 40 &&
                y >= 32 &&
                y <= window.innerHeight + 6 &&
                x >= 40 &&
                x <= window.innerWidth + 6;
            if (!inViewport) {
                el.style.visibility = 'hidden';
                return false;
            }
            el.style.visibility = 'visible';
            el.style.left = Math.round(x) + 'px';
            el.style.top = Math.round(y) + 'px';
            return true;
        };

        const hideHoverPillNow = () => {
            if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
            hoveredImg = null;
            hoveredKey = null;
            hoverPill.classList.remove('visible');
            hoverPill.classList.add('hidden');
        };

        const scheduleHideHoverPill = () => {
            if (hideTimer) clearTimeout(hideTimer);
            hideTimer = setTimeout(() => {
                if (!pointerOverHoverPill) {
                    hideHoverPillNow();
                }
            }, 95);
        };

        const showHoverPillFor = (img, key) => {
            if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
            hoveredImg = img;
            hoveredKey = key;
            const r = img.getBoundingClientRect();
            if (!positionPillForRect(hoverPill, r)) {
                hideHoverPillNow();
                return;
            }
            hoverPill.classList.remove('hidden');
            hoverPill.classList.add('visible');
        };

        const createPersistentPill = (img, key, mode) => {
            const el = document.createElement('button');
            el.type = 'button';
            configurePersistentPill(el, mode);
            el.addEventListener('click', (e) => {
                e.preventDefault();
                e.stopPropagation();
                if (persistentPills.get(img)?.mode !== 'busy') {
                    triggerAction(key);
                }
            });
            layer.appendChild(el);
            const entry = { el, key, mode };
            persistentPills.set(img, entry);
            return entry;
        };

        const configurePersistentPill = (el, mode) => {
            if (mode === 'busy') {
                el.className = 'cap visible';
                el.title = '翻译中… / Translating…';
                el.setAttribute('aria-label', '翻译中');
                el.innerHTML = '<span class="icon-slot">' + SVG_FRAME_BUSY + '</span><span class="label">翻译中</span>';
            } else {
                el.className = 'cap visible compact';
                el.title = '已翻译，点击显示原图 / Show original image';
                el.setAttribute('aria-label', '看原图');
                el.innerHTML =
                    '<span class="icon-slot">' +
                        '<span class="icon-layer icon-check">' + SVG_CHECK + '</span>' +
                        '<span class="icon-layer icon-undo">' + SVG_UNDO + '</span>' +
                    '</span>' +
                    '<span class="label">看原图</span>';
            }
        };

        const positionSweepMask = (mask, img) => {
            const r = img.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0 || r.bottom < 0 || r.top > window.innerHeight) {
                mask.style.visibility = 'hidden';
                return;
            }
            const cs = window.getComputedStyle(img);
            mask.style.visibility = 'visible';
            mask.style.left = Math.round(r.left) + 'px';
            mask.style.top = Math.round(r.top) + 'px';
            mask.style.width = Math.round(r.width) + 'px';
            mask.style.height = Math.round(r.height) + 'px';
            mask.style.borderRadius = cs.borderRadius || '0px';
        };

        const startImageSweep = (img, prevSrc, direction) => {
            if (!img || !img.isConnected) return null;
            if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return null;

            const existing = activeSweeps.get(img);
            if (existing) {
                existing.remove();
                activeSweeps.delete(img);
            }

            const cs = window.getComputedStyle(img);
            const mask = document.createElement('div');
            mask.className = 'sweep-mask ' + (direction === 'reverse' ? 'reverse' : 'forward');

            if (prevSrc) {
                const oldImg = document.createElement('img');
                oldImg.className = 'sweep-old';
                oldImg.alt = '';
                oldImg.decoding = 'sync';
                oldImg.src = prevSrc;
                oldImg.style.objectFit = cs.objectFit || 'fill';
                oldImg.style.objectPosition = cs.objectPosition || '50% 50%';
                mask.appendChild(oldImg);
            }

            const beam = document.createElement('div');
            beam.className = 'sweep-beam';
            mask.appendChild(beam);
            positionSweepMask(mask, img);
            layer.insertBefore(mask, layer.firstChild);
            activeSweeps.set(img, mask);

            let cleaned = false;
            const cleanup = () => {
                if (cleaned) return;
                cleaned = true;
                mask.remove();
                if (activeSweeps.get(img) === mask) activeSweeps.delete(img);
            };
            beam.addEventListener('animationend', cleanup, { once: true });

            return () => {
                if (cleaned || !mask.isConnected) return;
                positionSweepMask(mask, img);
                void mask.offsetWidth;
                mask.classList.add('running');
                setTimeout(cleanup, 1350);
            };
        };

        const runSweepAfterDecode = (img, trigger) => {
            if (!trigger) return;
            let fired = false;
            const fire = () => {
                if (fired) return;
                fired = true;
                trigger();
            };
            if (img.complete && img.naturalWidth > 0) {
                if (img.decode) {
                    img.decode().then(fire, fire);
                } else {
                    fire();
                }
            } else {
                img.addEventListener('load', fire, { once: true });
                setTimeout(fire, 180);
            }
        };

        const syncImagesAndPersistentPills = () => {
            const imgs = document.querySelectorAll('img');
            const activePersistent = new Set();
            const revealedThisPass = new Set();
            const revertedThisPass = new Set();

            for (const img of imgs) {
                const key = resolveImageKey(img);
                if (!key) continue;

                // Attach one-time load listener so late-loaded remote images update positions immediately
                if (!img.__mailingoLoadBound) {
                    img.__mailingoLoadBound = true;
                    img.addEventListener('load', scheduleSync, { passive: true });
                }

                const state = payload.badges && payload.badges[key];
                const prevState = prevBadges && prevBadges[key];
                const outURL = payload.outputURLs && payload.outputURLs[key];
                const visibleBeforeSwap = isVisibleAndLoaded(img);
                const prevSrc = img.getAttribute('src') || img.src || '';

                // In-place image source swap (no WKWebView full reload!)
                if (state === 'restore' && outURL) {
                    const swappedNow = prevSrc !== outURL;
                    const shouldSweep = swappedNow && visibleBeforeSwap && (prevState === 'busy' || pendingRevealKeys.has(key));
                    let triggerSweep = null;
                    if (shouldSweep) {
                        revealedThisPass.add(key);
                        triggerSweep = startImageSweep(img, prevSrc, 'forward');
                    }
                    if (swappedNow) {
                        img.setAttribute('src', outURL);
                    }
                    if (triggerSweep) {
                        runSweepAfterDecode(img, triggerSweep);
                    }
                } else {
                    const orig = originalSrcs.get(img);
                    const swappedBack = !!(orig && prevSrc !== orig);
                    const shouldRevertSweep = swappedBack && visibleBeforeSwap && (prevState === 'restore' || pendingRevertKeys.has(key));
                    let triggerSweep = null;
                    if (shouldRevertSweep) {
                        revertedThisPass.add(key);
                        triggerSweep = startImageSweep(img, prevSrc, 'reverse');
                    }
                    if (swappedBack) {
                        img.setAttribute('src', orig);
                    }
                    if (triggerSweep) {
                        runSweepAfterDecode(img, triggerSweep);
                    }
                }

                if ((state === 'busy' || state === 'restore') && (visibleBeforeSwap || isVisibleAndLoaded(img))) {
                    activePersistent.add(img);
                    const existing = persistentPills.get(img);
                    if (!existing) {
                        const created = createPersistentPill(img, key, state);
                        positionPillForRect(created.el, img.getBoundingClientRect());
                    } else {
                        if (existing.mode !== state) {
                            existing.mode = state;
                            configurePersistentPill(existing.el, state);
                        }
                        existing.key = key;
                        positionPillForRect(existing.el, img.getBoundingClientRect());
                    }
                }
            }

            for (const k of revealedThisPass) {
                pendingRevealKeys.delete(k);
            }
            for (const k of revertedThisPass) {
                pendingRevertKeys.delete(k);
            }
            prevBadges = Object.assign({}, payload.badges || {});

            // Clean up persistent pills whose image returned to idle or disappeared
            for (const [img, entry] of persistentPills.entries()) {
                if (!activePersistent.has(img)) {
                    entry.el.remove();
                    persistentPills.delete(img);
                }
            }

            // Sync currently hovered untranslated image pill
            if (hoveredImg) {
                const state = hoveredKey && payload.badges && payload.badges[hoveredKey];
                if (state !== 'translate' || !isEligibleForHoverBadge(hoveredImg, hoveredKey)) {
                    hideHoverPillNow();
                } else {
                    positionPillForRect(hoverPill, hoveredImg.getBoundingClientRect());
                }
            }
        };

        const syncPositionsOnly = () => {
            for (const [img, mask] of activeSweeps.entries()) {
                if (img.isConnected) {
                    positionSweepMask(mask, img);
                } else {
                    mask.remove();
                    activeSweeps.delete(img);
                }
            }
            for (const [img, entry] of persistentPills.entries()) {
                if (isVisibleAndLoaded(img)) {
                    positionPillForRect(entry.el, img.getBoundingClientRect());
                } else {
                    entry.el.style.visibility = 'hidden';
                }
            }
            if (hoveredImg && hoveredKey) {
                const state = payload.badges && payload.badges[hoveredKey];
                if (state === 'translate' && isEligibleForHoverBadge(hoveredImg, hoveredKey)) {
                    positionPillForRect(hoverPill, hoveredImg.getBoundingClientRect());
                } else {
                    hideHoverPillNow();
                }
            }
        };

        const scheduleSync = () => {
            if (rafPending) return;
            rafPending = true;
            requestAnimationFrame(() => {
                rafPending = false;
                syncImagesAndPersistentPills();
            });
        };

        const schedulePositions = () => {
            if (rafPending) return;
            rafPending = true;
            requestAnimationFrame(() => {
                rafPending = false;
                syncPositionsOnly();
            });
        };

        // Expand compact translated pill smoothly when hovering anywhere on that translated image
        let expandedPersistentImg = null;
        const setExpandedPersistent = (img) => {
            if (expandedPersistentImg === img) return;
            if (expandedPersistentImg) {
                const prev = persistentPills.get(expandedPersistentImg);
                if (prev) prev.el.classList.remove('expanded');
            }
            expandedPersistentImg = img;
            if (img) {
                const next = persistentPills.get(img);
                if (next && next.mode === 'restore') {
                    next.el.classList.add('expanded');
                }
            }
        };

        const findImageAtPoint = (clientX, clientY) => {
            if (document.elementsFromPoint) {
                const els = document.elementsFromPoint(clientX, clientY);
                for (const el of els) {
                    if (el === host) return { onHost: true, img: null };
                    if (el.tagName === 'IMG') return { onHost: false, img: el };
                }
                return { onHost: false, img: null };
            }
            const target = document.elementFromPoint(clientX, clientY);
            if (!target) return { onHost: false, img: null };
            if (target === host) return { onHost: true, img: null };
            if (target.tagName === 'IMG') return { onHost: false, img: target };
            return { onHost: false, img: null };
        };

        const onPointerMove = (e) => {
            if (pointerOverHoverPill) return;
            const hit = findImageAtPoint(e.clientX, e.clientY);
            if (hit.onHost) return;
            const img = hit.img;
            if (!img) {
                setExpandedPersistent(null);
                if (hoveredImg) scheduleHideHoverPill();
                return;
            }
            const key = resolveImageKey(img);
            const state = key && payload.badges && payload.badges[key];
            if (state === 'restore') {
                hideHoverPillNow();
                setExpandedPersistent(img);
                return;
            }
            setExpandedPersistent(null);
            if (state === 'translate' && isEligibleForHoverBadge(img, key)) {
                showHoverPillFor(img, key);
            } else if (hoveredImg) {
                scheduleHideHoverPill();
            }
        };

        const onDocumentLeave = () => {
            setExpandedPersistent(null);
            if (!pointerOverHoverPill) scheduleHideHoverPill();
        };

        const onScroll = () => {
            // Hide idle hover pill on scroll so it never trails behind scrolling content
            if (hoveredImg && !pointerOverHoverPill) hideHoverPillNow();
            schedulePositions();
        };

        document.addEventListener('mousemove', onPointerMove, { passive: true });
        document.addEventListener('mouseleave', onDocumentLeave, { passive: true });
        window.addEventListener('scroll', onScroll, { passive: true, capture: true });
        window.addEventListener('resize', schedulePositions, { passive: true });

        window.__mailingoUpdateImageBadges = (nextPayload) => {
            payload = nextPayload || { badges: {}, outputURLs: {} };
            syncImagesAndPersistentPills();
        };

        window.__mailingoDestroyImageBadges = () => {
            document.removeEventListener('mousemove', onPointerMove);
            document.removeEventListener('mouseleave', onDocumentLeave);
            window.removeEventListener('scroll', onScroll, { capture: true });
            window.removeEventListener('resize', schedulePositions);
            if (hideTimer) { clearTimeout(hideTimer); hideTimer = null; }
            host.remove();
            delete window.__mailingoUpdateImageBadges;
            delete window.__mailingoDestroyImageBadges;
        };

        syncImagesAndPersistentPills();
    }
    """#
}
