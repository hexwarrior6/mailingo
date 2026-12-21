import EmailCore
import SwiftUI

/// 单栏邮件阅读视图：Apple Mail 风格的邮件头直接注入到 `EmailWebView` 顶部，
/// 长邮件向下滚动时邮件头随正文一起原生滑走，不固定占空间。
struct PreviewPane: View {

    /// 右上角语言标签（如双语模式下的 `原文` / `译文`），单栏模式传 nil。
    var paneTag: String?
    /// 开发者模式统计副标题（字符数 / 段数）。
    let subtitle: String?
    var header: InspectorModel.EmailHeaderMetadata?
    var subject: String?
    /// 双语模式下锁单行标题，保证左右两栏顶边像素级对齐；
    /// 单栏模式下放宽到两行，长标题更舒展。
    var subjectLineLimit: Int = 2
    /// 是否正在翻译（在译文栏右上角显示安静的小指示器）。
    var isTranslating: Bool = false
    let html: String
    /// MIME 里解出来的内嵌资源，用来显示 `cid:` 引用的图片。
    let inlineResources: [String: InlineResource]
    /// 是否允许加载外部图片（默认关闭，和 Mail 行为一致）。
    let allowsRemoteContent: Bool
    var accent: Color = .secondary
    /// 开发者模式才展示统计副标题与保真染色分隔线；普通模式完全贴合 Apple Mail。
    var showsDiagnostics: Bool = false
    /// 图片翻译呈现层（角标 + 译文图源切换）。nil = 不显示角标。
    var imageTranslation: EmailWebView.ImageTranslationPresentation?

    var body: some View {
        EmailWebView(
            html: html,
            inlineResources: inlineResources,
            allowsRemoteContent: allowsRemoteContent,
            headerPayload: headerPayload,
            imageTranslation: imageTranslation
        )
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var headerPayload: MailHeaderInjector.Payload {
        let displaySubject: String = {
            if let subject, !subject.isEmpty { return subject }
            return "(无主题)"
        }()
        let accentHex: String? = {
            guard showsDiagnostics else { return nil }
            if accent == .green { return "rgba(52, 199, 89, 0.55)" }
            if accent == .red { return "rgba(255, 59, 48, 0.65)" }
            return nil
        }()
        return MailHeaderInjector.Payload(
            initials: header?.initials ?? "?",
            senderName: header?.senderName ?? "",
            senderAddress: header?.senderAddress ?? "",
            rawFrom: header?.rawFrom ?? "",
            subject: displaySubject,
            subjectLineLimit: subjectLineLimit,
            recipientSummary: header?.recipientDisplay ?? "",
            rawTo: header?.rawTo ?? "",
            rawCc: header?.rawCc ?? "",
            dateDisplay: formattedDate,
            dateDetail: header?.date.map { Self.detailDateFormatter.string(from: $0) } ?? "",
            paneTag: paneTag ?? "",
            isTranslating: isTranslating,
            showsDiagnostics: showsDiagnostics,
            diagnosticSubtitle: subtitle ?? "",
            accentHex: accentHex,
            messageID: header?.messageID
        )
    }

    private var formattedDate: String {
        guard let date = header?.date else { return "" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        }
        if calendar.isDateInYesterday(date) {
            return "昨天 \(Self.timeFormatter.string(from: date))"
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return Self.monthDayFormatter.string(from: date)
        }
        return Self.fullDateFormatter.string(from: date)
    }

    // MARK: - 日期格式

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let monthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy/M/d"
        return f
    }()

    private static let detailDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}
