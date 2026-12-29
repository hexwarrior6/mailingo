import CoreGraphics
import Foundation
import ImageIO

/// 图片翻译渲染契约（状态枚举、译文图源自定义 scheme 与像素尺寸初筛）。
///
/// 悬浮操作胶囊与译图切换动画已迁移至 `App/ImageTranslationBadgeInjector.swift`
/// 的 Shadow DOM 悬浮层，不再向邮件 HTML 注入任何 `<span>` 或 `<a>` 标签；
/// 本模块只保留与 `EmailCore` / `WKURLSchemeHandler` 共享的无 UI 契约与像素初筛。
public enum ImageTranslationOverlay {

    /// 译文图的图源 scheme。翻译完成后原图的 `src` 会被原地切换为这个 scheme ——
    /// **URL 必须变化**：WKWebView 会缓存自定义 scheme 的响应，同 URL 重载
    /// 拿到的还是缓存的原图字节，换 scheme 才能确保拉取最新译文图。
    public static let outputScheme = "mailingo-imgout"

    /// 角标形态。由 App 层根据每张图的状态映射而来。
    public enum Badge: Equatable, Sendable {
        /// 未翻译：点击开始翻译
        case translate
        /// 翻译中
        case busy
        /// 已翻译（图已是渲染译文）：点击切回原图
        case restore
    }

    /// 从译文图 scheme 的 URL 里取回图源键（内联 = Content-ID，外部 = 完整 URL）。
    public static func contentID(fromOutputURL url: URL) -> String? {
        let prefix = "\(outputScheme)://"
        var raw = url.absoluteString
        guard raw.hasPrefix(prefix) else { return nil }

        raw = String(raw.dropFirst(prefix.count))
        if let query = raw.firstIndex(of: "?") { raw = String(raw[raw.startIndex..<query]) }
        guard !raw.isEmpty else { return nil }

        return raw.removingPercentEncoding ?? raw
    }

    /// 生成译文图的 `src`。键既可以是 Content-ID 也可以是外部 URL ——
    /// 一律做 percent-encoding（Content-ID 里有 `@`，URL 里有 `:?&`）。
    public static func outputURLString(forKey key: String) -> String {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: CIDReferenceRewriter.unreservedCharacters) ?? key
        return "\(outputScheme)://\(encoded)"
    }

    /// 校验图片字节是否满足可翻译尺寸（排除小图标、社媒图标、单像素追踪图与签名徽标）。
    public static func isTranslatableImage(data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return false
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        return isLikelyTranslatable(width: width, height: height)
    }

    /// 判断指定的像素宽高是否是值得翻译的图片（过滤小于 64×48 的小图标、单像素占位图与狭长签名徽标）。
    public static func isLikelyTranslatable(width: Int, height: Int) -> Bool {
        guard width >= 64, height >= 48 else { return false }
        let ratio = Double(width) / Double(height)
        if ratio > 2.5 && height < 100 {
            return false
        }
        return true
    }
}
