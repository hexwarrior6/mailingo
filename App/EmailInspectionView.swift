import EmailCore
import SwiftUI
import TranslationCore
import UniformTypeIdentifiers

/// 主翻译视图：展示邮件原文、译文或双语并排对照。
///
/// 开发者模式打开时，才在原界面上增量呈现 `.eml` 导入、调试引擎切换、
/// 保真度指标与片段明细表 —— 正式用户与开发者共用同一份布局代码。
struct EmailInspectionView: View {

    @ObservedObject var model: InspectorModel

    /// 语言对菜单里「管理语言包…」要打开设置窗口。
    @Environment(\.openSettings) private var openSettings

    @State private var isImporting = false
    @AppStorage("inspector.showSegments") private var isSegmentsVisible = false
    @AppStorage("inspector.displayMode") private var displayMode: DisplayMode = .bilingual
    /// 开发者模式：只影响「多显示哪些调试面板」，不影响布局代码本身。
    @AppStorage(DeveloperMode.storageKey) private var isDeveloperMode = false
    /// 是否加载外部图片。默认**关闭** —— 远程图片是最常见的追踪手段，
    /// 发件人靠它知道你什么时候、看了几次。和 Mail 的行为一致。
    @AppStorage(InspectorModel.allowsRemoteContentKey) private var allowsRemoteContent = false

    /// 看什么：只看原文 / 只看译文 / 双语并排。
    ///
    /// 单独看某一侧在窄窗口（并排放在半屏时）里特别有用 ——
    /// 两个窗格各占一半会把邮件挤得很窄。
    enum DisplayMode: String, CaseIterable, Identifiable {
        case original
        case translated
        case bilingual

        var id: String { rawValue }

        var label: String {
            switch self {
            case .original: "原文"
            case .translated: "译文"
            case .bilingual: "双语"
            }
        }

        var symbol: String {
            switch self {
            case .original: "doc.plaintext"
            case .translated: "character.book.closed"
            case .bilingual: "rectangle.split.2x1"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            actionBar
            statusBanner
            mailFollowNotice

            if isDeveloperMode {
                developerControlStrip
            }

            if isDeveloperMode, let inspection = model.inspection {
                developerSummaryBar(inspection)
            }

            if let inspection = model.inspection, case .loaded = model.state {
                remoteContentNotice(inspection)
            }

            // 主内容区：所有状态统一装在一个带圆角和轻阴影的容器框里，
            // 外围保留柔和的窗口底色，保持完整 macOS App 的层次感。
            mainCardContainer
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, isDeveloperMode ? 8 : 12)

            if isDeveloperMode, let inspection = model.inspection, case .loaded = model.state {
                Divider()
                segmentsToggleBar(count: inspection.segments.count)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeOut(duration: 0.22), value: model.translationStatus)
        .animation(.easeOut(duration: 0.22), value: model.mailFollowStatus)
        .animation(.easeOut(duration: 0.22), value: allowsRemoteContent)
        .navigationTitle(windowTitleText)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                retranslateButton
                languagePairMenu
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [UTType(filenameExtension: "eml") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await model.load(fileURL: url) }
            }
        }
    }

    // MARK: - 顶部标题（原生标题栏）+ 第二行操作栏

    private var windowTitleText: String {
        guard case .loaded = model.state else { return "Mailingo" }
        let original = model.currentSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        let translated = model.translatedSubject?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch displayMode {
        case .original:
            return original.isEmpty ? "Mailingo" : original
        case .translated, .bilingual:
            if let translated, !translated.isEmpty { return translated }
            return original.isEmpty ? "Mailingo" : original
        }
    }

    /// 第二行操作栏：左侧切换阅读模式，右侧放置带文字的常用开关，直观好点。
    private var actionBar: some View {
        HStack(spacing: 10) {
            displayModePicker
            Spacer(minLength: 8)
            followMailButton
            remoteContentButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var displayModePicker: some View {
        Picker("视图", selection: $displayMode) {
            ForEach(DisplayMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("切换原文、译文或双语并排对照；双语模式下可拖拽中间分隔线调整宽度")
    }

    private var followMailButton: some View {
        Toggle(isOn: $model.followsMailSelection) {
            Label("跟随 Mail", systemImage: "link")
                .font(.system(size: 12))
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .tint(.accentColor)
        .help(model.followsMailSelection
              ? "已开启：在 Mail 中切换邮件时自动同步并翻译"
              : "开启后自动同步 Mail 中当前选中的邮件")
    }

    private var remoteContentButton: some View {
        Toggle(isOn: $allowsRemoteContent) {
            Label(
                allowsRemoteContent ? "已显示图片" : "远程图片",
                systemImage: allowsRemoteContent ? "photo.badge.checkmark" : "photo.badge.exclamationmark"
            )
            .font(.system(size: 12))
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .tint(.accentColor)
        .help(allowsRemoteContent
              ? "已载入外部图片；点击恢复拦截以保护隐私"
              : "默认拦截外部图片（防止发件人追踪已读）；点击载入")
    }

    private var retranslateButton: some View {
        Button {
            // 必须**绕过缓存**：有缓存时普通重翻是个空操作，
            // 用户就没法纠正一个翻坏的译文了。
            Task { await model.retranslate() }
        } label: {
            Label("重新翻译", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(!canRetranslate)
        .help("重新翻译当前邮件（忽略缓存）· ⌘R")
    }

    private var canRetranslate: Bool {
        switch model.state {
        case .loaded, .failed: true
        case .idle, .loading: false
        }
    }

    /// 翻译语言对：源语言可自动检测，也可手动指定 —— 跟网页翻译一致。
    private var languagePairMenu: some View {
        Menu {
            Picker("源语言", selection: $model.sourceLanguage) {
                Text("自动检测").tag(Locale.Language?.none)
                ForEach(model.supportedLanguages, id: \.self) { language in
                    Text(TranslationLanguages.displayName(for: language))
                        .tag(Optional(language))
                }
            }
            Picker("目标语言", selection: $model.targetLanguage) {
                ForEach(model.supportedLanguages, id: \.self) { language in
                    Text(TranslationLanguages.displayName(for: language))
                        .tag(language)
                }
            }
            Divider()
            Button("管理语言包…") { openSettings() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                Text(languagePairLabel)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.system(size: 12))
            .frame(maxWidth: 150, alignment: .trailing)
        }
        .fixedSize(horizontal: true, vertical: true)
        .help("翻译语言：\(languagePairDescription)")
    }

    /// 菜单标签上的紧凑写法：默认（自动检测）只显示目标语言；手动钉住源语言时才显示箭头。
    private var languagePairLabel: String {
        guard let source = model.sourceLanguage else {
            return TranslationLanguages.displayName(for: model.targetLanguage)
        }
        return "\(TranslationLanguages.displayName(for: source)) → \(TranslationLanguages.displayName(for: model.targetLanguage))"
    }

    /// 完整写法（给 tooltip）：源为自动检测时明确说"自动检测"。
    private var languagePairDescription: String {
        let source = model.sourceLanguage.map { TranslationLanguages.displayName(for: $0) } ?? "自动检测"
        return "\(source) → \(TranslationLanguages.displayName(for: model.targetLanguage))"
    }

    /// 开发者模式专属的紧凑控制条（不挤占主标题栏）。
    private var developerControlStrip: some View {
        HStack(spacing: 10) {
            Picker("引擎", selection: $model.engineChoice) {
                ForEach(InspectorModel.EngineChoice.allCases) { choice in
                    Text(choice.label).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(minWidth: 190, idealWidth: 220, maxWidth: 250)

            if let message = model.currentMessage {
                Text("id \(message.id)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button("导入 .eml…") { isImporting = true }
                .controlSize(.small)

            Button("自检") {
                Task { await model.runDiagnostics(allowDownloadTrigger: true) }
            }
            .controlSize(.small)
            .disabled(model.inspection == nil)
            .help("运行翻译链路自检并写入 translation-selftest.log")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    // MARK: - 翻译状态

    @ViewBuilder
    private var statusBanner: some View {
        switch model.translationStatus {
        case .idle:
            EmptyView()

        case .running(let done, let total):
            noticePill(color: .accentColor) {
                ProgressView().controlSize(.small)
                Text("正在翻译（\(done)/\(total)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

        case .imageRunning:
            noticePill(color: .accentColor) {
                ProgressView().controlSize(.small)
                Text("正在翻译图片…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

        case .failed(let message):
            noticePill(color: .orange) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).font(.caption).textSelection(.enabled)
                Spacer()
                Button("重试") {
                    Task { await model.retranslate() }
                }
                .font(.caption)
                .controlSize(.small)
            }
        }
    }

    private func noticePill<Content: View>(
        color: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 8, content: content)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(color.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(color.opacity(0.18), lineWidth: 0.5)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var stateAnimationKey: String {
        switch model.state {
        case .idle: "idle"
        case .loading: "loading"
        case .failed: "failed"
        case .loaded: "loaded"
        }
    }

    // MARK: - 主体圆角容器

    private var mainCardContainer: some View {
        Group {
            switch model.state {
            case .idle:
                emptyState
                    .transition(.opacity)
            case .loading:
                loadingState
                    .transition(.opacity)
            case .failed(let message):
                placeholder(message, isError: true)
                    .transition(.opacity)
            case .loaded:
                if let inspection = model.inspection {
                    cardContent(inspection)
                        .transition(.opacity)
                } else {
                    emptyState
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: stateAnimationKey)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
                .shadow(color: Color.black.opacity(0.05), radius: 5, x: 0, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 1)
        )
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("正在载入邮件…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func cardContent(_ inspection: EmailInspection) -> some View {
        if isDeveloperMode, isSegmentsVisible {
            VSplitView {
                previews(inspection)
                    .frame(minHeight: 160)
                segmentsTable(inspection)
                    .frame(minHeight: 96)
            }
        } else {
            previews(inspection)
        }
    }

    /// 「跟随 Mail」出问题时的提示。
    ///
    /// 权限被拒**必须**说出来：否则用户打开了开关却毫无反应，只能干等。
    @ViewBuilder
    private var mailFollowNotice: some View {
        switch model.mailFollowStatus {
        case .off, .following:
            EmptyView()

        case .waiting(let reason):
            noticePill(color: .secondary) {
                ProgressView().controlSize(.small)
                Text(reason).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

        case .permissionDenied:
            noticePill(color: .orange) {
                Image(systemName: "lock.fill").foregroundStyle(.orange)
                Text("需要「自动化」权限以同步 Mail 选中邮件")
                    .font(.caption)
                Spacer(minLength: 8)
                Button("前往设置") { model.openAutomationSettings() }
                    .controlSize(.small)
            }
            .help("系统设置 → 隐私与安全性 → 自动化 → 勾选 Mailingo")

        case .failed(let reason):
            noticePill(color: .orange) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(reason).font(.caption).textSelection(.enabled)
                Spacer(minLength: 0)
            }
        }
    }

    /// 外部图片被拦截时的隐私提示条。
    @ViewBuilder
    private func remoteContentNotice(_ inspection: EmailInspection) -> some View {
        let count = RemoteContentScanner.remoteImageCount(in: inspection.originalHTML)
        if !allowsRemoteContent, count > 0 {
            noticePill(color: .secondary) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.secondary)
                Text("已拦截 \(count) 张外部图片以保护隐私")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("显示图片") { allowsRemoteContent = true }
                    .controlSize(.small)
            }
            .help("发件人可通过外部图片得知你何时、阅读了几次这封邮件")
        }
    }

    /// 按显示模式渲染。无外框卡片感，直接铺满窗口，与 Apple 原生 Mail 并排观感一致。
    @ViewBuilder
    private func previews(_ inspection: EmailInspection) -> some View {
        switch displayMode {
        case .original:
            originalPane(inspection, showsTag: false, subjectLineLimit: 2)

        case .translated:
            translatedPane(inspection, showsTag: false, subjectLineLimit: 2)

        case .bilingual:
            HSplitView {
                originalPane(inspection, showsTag: true, subjectLineLimit: 1)
                translatedPane(inspection, showsTag: true, subjectLineLimit: 1)
            }
        }
    }

    private func originalPane(_ inspection: EmailInspection, showsTag: Bool, subjectLineLimit: Int) -> some View {
        PreviewPane(
            paneTag: showsTag ? "原文" : nil,
            subtitle: "\(inspection.originalHTML.count) 字符",
            header: model.currentHeader,
            subject: model.currentSubject.isEmpty ? nil : model.currentSubject,
            subjectLineLimit: subjectLineLimit,
            html: inspection.originalHTML,
            inlineResources: inspection.decoded.inlineResources,
            allowsRemoteContent: allowsRemoteContent,
            accent: .secondary,
            showsDiagnostics: isDeveloperMode
        )
    }

    private func translatedPane(_ inspection: EmailInspection, showsTag: Bool, subjectLineLimit: Int) -> some View {
        let translatedTitle = model.translatedSubject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displaySubject: String? = {
            if let translatedTitle, !translatedTitle.isEmpty { return translatedTitle }
            return model.currentSubject.isEmpty ? nil : model.currentSubject
        }()
        let isTranslating: Bool = {
            if case .running = model.translationStatus { return true }
            if case .imageRunning = model.translationStatus { return true }
            return false
        }()
        let tag: String? = {
            if !model.isShowingRealTranslation {
                return "调试 · \(model.engineChoice.label)"
            }
            return showsTag ? "译文 · \(TranslationLanguages.displayName(for: model.targetLanguage))" : nil
        }()

        return PreviewPane(
            paneTag: tag,
            subtitle: "\(inspection.segments.count) 段",
            header: model.currentHeader,
            subject: displaySubject,
            subjectLineLimit: subjectLineLimit,
            isTranslating: isTranslating,
            html: inspection.splicedHTML,
            inlineResources: inspection.decoded.inlineResources,
            allowsRemoteContent: allowsRemoteContent,
            accent: inspection.fidelity.nonTextBytesIdentical ? .green : .red,
            showsDiagnostics: isDeveloperMode,
            imageTranslation: imageTranslationPresentation(for: inspection)
        )
    }

    /// 图片翻译的呈现层：**每张可翻的图都应有角标** ——
    /// 未翻译 = 「译」（idle 的图不在状态字典里，必须先铺上默认角标），
    /// 翻译中 = 「…」，已翻译 = 「原」（点它切回原图），失败 = 「译」可重试。
    /// 内联图始终参与；外部图只在远程内容被放行时参与（拦截中的图连显示都没有）。
    private func imageTranslationPresentation(for inspection: EmailInspection) -> EmailWebView.ImageTranslationPresentation {
        var badges: [String: ImageTranslationOverlay.Badge] = [:]
        for (cid, resource) in inspection.decoded.inlineResources {
            let mime = resource.mimeType.lowercased()
            guard mime.hasPrefix("image/"), !mime.contains("gif") else { continue }
            // 过滤小图标（如社媒图标、间距点、追踪像素等），避免破坏行内排版与落款区域
            guard ImageTranslationOverlay.isTranslatableImage(data: resource.data) else { continue }
            badges[cid] = .translate
        }
        if allowsRemoteContent {
            for url in RemoteContentScanner.remoteImageURLs(in: inspection.splicedHTML) {
                badges[url] = .translate
            }
        }
        for (key, state) in model.imageTranslations {
            switch state {
            // 翻译中角标变旋转 loader —— 滚动位置由 EmailWebView 的恢复机制保证
            case .running: badges[key] = .busy
            case .failed: badges[key] = .translate
            case .translated: badges[key] = .restore
            }
        }
        return EmailWebView.ImageTranslationPresentation(
            badges: badges,
            results: model.translatedImageResults,
            onAction: { key in model.imageAction(for: key) }
        )
    }

    private func developerSummaryBar(_ inspection: EmailInspection) -> some View {
        developerSummary(inspection)
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 开发者专属的指标区。
    @ViewBuilder
    private func developerSummary(_ inspection: EmailInspection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // 窄窗口下 chip 会溢出，放进横向滚动容器里
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("原始 MIME \(model.sourceBytes) B", color: .blue)
                    chip("提取 \(inspection.segments.count) 段", color: .blue)
                    chip("改动 \(inspection.fidelity.changedSegmentCount) 段", color: .blue)
                    chip(
                        inspection.fidelity.nonTextBytesIdentical ? "非文本字节一致" : "非文本字节被改动",
                        color: inspection.fidelity.nonTextBytesIdentical ? .green : .red
                    )
                    chip(
                        inspection.fidelity.tagSequenceIdentical ? "标签序列一致" : "标签序列被改动",
                        color: inspection.fidelity.tagSequenceIdentical ? .green : .red
                    )
                    if inspection.usedPlainTextFallback {
                        chip("纯文本回退", color: .orange)
                    }

                    // 被标签切开的孤立虚词：无上下文引擎下会保留原文
                    let orphanCount = inspection.segments.filter(\.isContextlessOrphan).count
                    if orphanCount > 0 {
                        chip(orphanChipLabel(count: orphanCount), color: .orange)
                    }

                    // 缓存命中情况：重开同一封邮件应该直接命中，不该再跑一次翻译
                    if let cache = cacheChip {
                        chip(cache.label, color: cache.color)
                    }
                }
            }

            Text(inspection.fidelity.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            if !inspection.decoded.structureSummary.isEmpty {
                Text(inspection.decoded.structureSummary.joined(separator: "   |   "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
        }
    }

    /// 缓存 chip 的文案与配色。未知状态不给 chip，免得空窗期闪一个假的结论。
    private var cacheChip: (label: String, color: Color)? {
        switch model.cacheStatus {
        case .unknown: nil
        case .hit: ("缓存命中", .green)
        case .missed: ("缓存未命中", .secondary)
        case .stored: ("已写入缓存", .blue)
        case .bypassed: ("已绕过缓存", .orange)
        case .skippedSameLanguage: ("已是目标语言（跳过）", .teal)
        }
    }

    /// 孤立片段那个 chip 的文案。
    ///
    /// 分两种情况是有意义的：Apple 这类看不到上下文的引擎会**跳过**它们
    /// （保留原文），而将来的 LLM 有上下文、会照常翻译。
    private func orphanChipLabel(count: Int) -> String {
        model.skipsContextlessOrphans
            ? "跳过 \(count) 段孤立片段"
            : "\(count) 段孤立片段（交给引擎翻）"
    }

    private func segmentsTable(_ inspection: EmailInspection) -> some View {
        Table(inspection.segments) {
            TableColumn("#") { segment in
                Text("\(segment.id)").monospacedDigit()
            }
            .width(36)

            TableColumn("类型") { segment in
                Text(segment.kind.rawValue)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(80)

            TableColumn("上下文") { segment in
                Text(segment.ancestorTags.suffix(3).joined(separator: " › "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .width(140)

            TableColumn("原文") { segment in
                Text(segment.sourceText).lineLimit(2).textSelection(.enabled)
            }
        }
    }

    /// 底部的折叠条。整条都可点，不只是一个箭头 —— 点击区域大得多。
    private func segmentsToggleBar(count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                isSegmentsVisible.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSegmentsVisible ? "chevron.down" : "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)

                Text("片段明细")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()

                Text(isSegmentsVisible ? "收起" : "展开")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .buttonStyle(.plain)
        .background(Color(nsColor: .controlBackgroundColor))
        .help(isSegmentsVisible ? "收起片段明细" : "展开片段明细")
    }

    // MARK: - 小组件

    private var emptyState: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.09))
                    .frame(width: 64, height: 64)
                Image(systemName: "envelope.open")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                Text("等待邮件")
                    .font(.headline)
                Text("在 Apple Mail 中打开邮件并点击「翻译」横幅，或点击上方「跟随 Mail」自动同步。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            HStack(spacing: 10) {
                Button("刷新") {
                    Task { await model.loadMostRecent() }
                }
                .controlSize(.regular)
                Button("设置…") {
                    openSettings()
                }
                .controlSize(.regular)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private func placeholder(_ message: String, isError: Bool = false) -> some View {
        VStack {
            Spacer()
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(isError ? .orange : .secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(24)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
