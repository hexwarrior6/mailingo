import AppKit
import Cache
import EmailCore
import Foundation
import MailIntegration
import os
import SwiftUI
import TranslationCore

/// 邮件解析看板的顶层协调器：负责当前邮件载入、正文与主题翻译编排、
/// 语言对与引擎切换；图片翻译与 Mail 跟随分别委派给独立协调器。
@MainActor
final class InspectorModel: ObservableObject {

    typealias MailFollowStatus = MailFollowCoordinator.Status
    typealias ImageTranslationState = ImageTranslationCoordinator.State

    enum EngineChoice: String, CaseIterable, Identifiable {
        case active
        case marker
        case identity

        var id: String { rawValue }

        var label: String {
            switch self {
            case .active: "当前引擎"
            case .marker: "标记替换"
            case .identity: "原样返回"
            }
        }
    }

    /// 正式翻译引擎。开发者模式的 marker/identity 三件套不在这里 ——
    /// 那是调试用的，见 `EngineChoice`。
    enum TranslationEngineChoice: String, CaseIterable, Identifiable {
        case apple
        case llm

        var id: String { rawValue }

        var label: String {
            switch self {
            case .apple: "Apple 系统翻译"
            case .llm: "大模型"
            }
        }
    }

    enum LoadState {
        case idle
        case loading
        case failed(String)
        case loaded
    }

    enum TranslationStatus: Equatable {
        case idle
        case running(done: Int, total: Int)
        case failed(String)
    }

    /// 缓存命中情况，给开发者面板看。
    enum CacheStatus: Equatable {
        case unknown
        case hit
        case missed
        case stored
        /// 用户点了「重新翻译」，这次没查缓存。
        case bypassed
        /// 原文已是目标语言，已自动跳过翻译（未请求引擎）。
        case skippedSameLanguage
    }

    /// 邮件标题在翻译请求与缓存字典中的保留 ID（正文片段从 0 开始，不冲突，
    /// 且 `EmailInspector.apply` 只查正文片段 ID，不影响 HTML 保真校验）。
    static let subjectSegmentID = -1

    // MARK: - 对外发布状态

    @Published private(set) var state: LoadState = .idle
    @Published private(set) var inspection: EmailInspection?
    @Published private(set) var translationStatus: TranslationStatus = .idle
    @Published private(set) var mailFollowStatus: MailFollowStatus = .off
    @Published private(set) var cacheStatus: CacheStatus = .unknown

    /// 已捕获的邮件（仅用于启动时定位最新邮件与后台补全更完整版本）。
    @Published private(set) var capturedMessages: [StoredMessage] = []
    /// 当前正在看的是哪一封。
    @Published private(set) var currentMessage: StoredMessage?
    /// 当前邮件标题（兼容直接打开的 `.eml` 文件，不仅仅依赖 `currentMessage`）。
    @Published private(set) var currentSubject: String = ""
    /// 当前邮件的头部展示元数据（发件人、收件人、抄送、日期、头像缩写）。
    @Published private(set) var currentHeader: EmailHeaderMetadata?
    /// 当前邮件标题的译文；未翻译完成或无标题时为 `nil`。
    @Published private(set) var translatedSubject: String?
    /// 系统翻译支持的语言（翻译菜单与设置面板共用的清单）。
    @Published private(set) var supportedLanguages: [Locale.Language] = []

    // MARK: - 持久化偏好

    @Published var followsMailSelection: Bool =
        UserDefaults.standard.bool(forKey: AppPreferences.followsMailSelectionKey) {
        didSet {
            UserDefaults.standard.set(followsMailSelection, forKey: AppPreferences.followsMailSelectionKey)
            guard oldValue != followsMailSelection else { return }
            mailFollowCoordinator.followPreferenceChanged(enabled: followsMailSelection)
        }
    }

    @Published var closesWithMail: Bool =
        UserDefaults.standard.object(forKey: AppPreferences.closesWithMailKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(closesWithMail, forKey: AppPreferences.closesWithMailKey)
            mailFollowCoordinator.resetNoViewerStreak()
        }
    }

    @Published var closesWithMailImmediately: Bool =
        UserDefaults.standard.bool(forKey: AppPreferences.closesWithMailImmediatelyKey) {
        didSet {
            UserDefaults.standard.set(
                closesWithMailImmediately,
                forKey: AppPreferences.closesWithMailImmediatelyKey
            )
            mailFollowCoordinator.resetNoViewerStreak()
        }
    }

    @Published var engineChoice: EngineChoice = .active {
        didSet {
            guard oldValue != engineChoice else { return }
            restartTranslation()
        }
    }

    @Published var translationEngineChoice: TranslationEngineChoice = {
        let raw = UserDefaults.standard.string(forKey: AppPreferences.translationEngineChoiceKey)
        return raw.flatMap(TranslationEngineChoice.init(rawValue:)) ?? .apple
    }() {
        didSet {
            guard oldValue != translationEngineChoice else { return }
            UserDefaults.standard.set(
                translationEngineChoice.rawValue,
                forKey: AppPreferences.translationEngineChoiceKey
            )
            restartTranslation()
        }
    }

    /// 源语言。`nil` = 自动检测。钉住源语言也是绕过自动检测误判的用户手段。
    @Published var sourceLanguage: Locale.Language? =
        AppPreferences.storedLanguage(forKey: AppPreferences.translationSourceLanguageKey) {
        didSet {
            guard oldValue != sourceLanguage else { return }
            UserDefaults.standard.set(
                sourceLanguage.map(\.minimalIdentifier) ?? "",
                forKey: AppPreferences.translationSourceLanguageKey
            )
            restartTranslation()
        }
    }

    /// 目标语言。默认简体中文（PRODUCT.md §7），可在翻译菜单里换。
    @Published var targetLanguage: Locale.Language =
        AppPreferences.storedLanguage(forKey: AppPreferences.translationTargetLanguageKey)
            ?? TranslationLanguages.simplifiedChinese {
        didSet {
            guard oldValue != targetLanguage else { return }
            UserDefaults.standard.set(
                targetLanguage.minimalIdentifier,
                forKey: AppPreferences.translationTargetLanguageKey
            )
            restartTranslation()
        }
    }

    // MARK: - 计算属性与子协调器代理

    /// 当前引擎是不是"看不到上下文"，因而孤立片段会被跳过、保留原文。
    var skipsContextlessOrphans: Bool { !effectiveEngine.hasFullContext }

    /// 当前显示的到底是不是真译文（关闭开发者模式或选用正式引擎时恒为 true）。
    var isShowingRealTranslation: Bool {
        !DeveloperMode.isOn || engineChoice == .active
    }

    var llmConfiguration: LLMTranslationConfiguration {
        AppPreferences.llmConfiguration()
    }

    var imageTranslationService: ImageTranslationService? {
        AppPreferences.imageTranslationService()
    }

    var imageTranslations: [String: ImageTranslationState] {
        imageCoordinator.states
    }

    var translatedImageResults: [String: TranslatedImage] {
        imageCoordinator.results
    }

    private(set) var sourceBytes: Int = 0

    // MARK: - 内部状态

    private let imageCoordinator = ImageTranslationCoordinator()
    private let mailFollowCoordinator = MailFollowCoordinator()
    private let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "follow")

    private var analysis: EmailAnalysis?
    private var translationTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var loadToken = UUID()
    private var runToken = UUID()
    private var launchedMessageID: String?
    private var lastHandledRequestNonce: String?
    private var currentInternetMessageID: String?
    private var lastMessagesDirectoryStamp: Date?

    init() {
        wireCoordinators()
    }

    private func wireCoordinators() {
        imageCoordinator.onStateChange = { [weak self] in
            self?.objectWillChange.send()
        }
        imageCoordinator.onFailure = { [weak self] message in
            self?.translationStatus = .failed(message)
        }

        mailFollowCoordinator.isFollowEnabled = { [weak self] in
            self?.followsMailSelection ?? false
        }
        mailFollowCoordinator.closesWithMail = { [weak self] in
            self?.closesWithMail ?? true
        }
        mailFollowCoordinator.closesWithMailImmediately = { [weak self] in
            self?.closesWithMailImmediately ?? false
        }
        mailFollowCoordinator.currentMessageID = { [weak self] in
            self?.currentMessage?.id
        }
        mailFollowCoordinator.onStatusChange = { [weak self] status in
            self?.mailFollowStatus = status
        }
        mailFollowCoordinator.onDirectoryActivity = { [weak self] in
            self?.refreshCapturedMessages(force: true)
        }
        mailFollowCoordinator.onLoadMessage = { [weak self] messageID in
            await self?.load(messageID: messageID, manual: false)
        }
    }

    // MARK: - 图片翻译代理

    func imageAction(for key: String) {
        imageCoordinator.handleAction(
            for: key,
            analysis: analysis,
            targetLanguage: targetLanguage,
            expectedToken: runToken,
            currentRunToken: { [weak self] in self?.runToken ?? UUID() }
        )
    }

    // MARK: - 语言清单

    /// 加载系统支持的语言清单，并把存储的选中值对齐到系统的标识符。
    func refreshSupportedLanguages() async {
        let languages = await TranslationLanguages.supported()
        if let reconciled = reconciled(targetLanguage, in: languages) {
            targetLanguage = reconciled
        }
        if let reconciled = reconciled(sourceLanguage, in: languages) {
            sourceLanguage = reconciled
        }
        supportedLanguages = languages
    }

    private func reconciled(_ language: Locale.Language?, in supported: [Locale.Language]) -> Locale.Language? {
        guard let language, !supported.contains(language) else { return language }
        let code = language.languageCode?.identifier
        return supported
            .filter { $0.languageCode?.identifier == code }
            .min { $0.minimalIdentifier.count < $1.minimalIdentifier.count } ?? language
    }

    // MARK: - 启动

    func bootstrap() async {
        _ = await TranslationCache.shared.purge(policy: AppPreferences.cachePolicy())
        mailFollowCoordinator.startWatchingMessagesDirectory()
        refreshCapturedMessages(force: true)
        await refreshSupportedLanguages()

        let cameFromBanner = launchedMessageID != nil
            || MessageStore.readPendingRequest() != nil
        if cameFromBanner {
            trace.notice("由 Mail 横幅唤起 → 只载入点的那一封，不抢最近一封")
        } else {
            await loadMostRecent()
        }
        await runDiagnostics(allowDownloadTrigger: false)
    }

    // MARK: - 载入

    func loadMostRecent() async {
        refreshCapturedMessages(force: true)
        if let newest = capturedMessages.first {
            await load(messageID: newest.id)
        } else {
            state = .idle
        }
    }

    func load(messageID: String, manual: Bool = true, ignoringCache: Bool = false) async {
        loadTask?.cancel()

        if translationStatus != .idle {
            trace.notice("载入新邮件 → 丢弃上一次的翻译进度")
        }
        translationTask?.cancel()
        runToken = UUID()
        translationStatus = .idle

        let token = UUID()
        loadToken = token

        trace.notice("load 开始 \(messageID, privacy: .public)（已取消上一个）")

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(
                messageID: messageID,
                manual: manual,
                ignoringCache: ignoringCache,
                token: token
            )
        }
        loadTask = task
        await task.value
    }

    private func performLoad(
        messageID: String,
        manual: Bool,
        ignoringCache: Bool,
        token: UUID
    ) async {
        if manual { mailFollowCoordinator.suppressUntilSelectionChanges() }

        let stored = MessageStore.message(id: messageID)

        guard let stored else {
            guard loadToken == token else { return }
            state = .failed("找不到邮件 \(messageID)，可能已经被清理掉了。")
            return
        }
        guard let raw = MessageStore.rawMessage(id: stored.id) else {
            guard loadToken == token else { return }
            state = .failed("邮件 \(messageID) 的原始内容读不出来。")
            return
        }

        guard loadToken == token else { return }

        currentMessage = stored
        currentSubject = stored.subject
        let parsedHeaders = MIMEHeaders.parse(raw)
        currentHeader = EmailHeaderMetadata.parse(
            rawFrom: stored.from,
            rawTo: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("to", in: parsedHeaders) ?? ""),
            rawCc: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("cc", in: parsedHeaders) ?? ""),
            date: stored.date,
            messageID: stored.id
        )
        translatedSubject = nil
        currentInternetMessageID = stored.internetMessageID
        do {
            try await analyze(data: raw, ignoringCache: ignoringCache, token: token)
        } catch is CancellationError {
            trace.notice("载入被取代 \(messageID, privacy: .public)（已取消，不再落地）")
        } catch {
            guard loadToken == token else { return }
            state = .failed("解析失败：\(error.localizedDescription)")
        }
    }

    /// 用户从「打开 .eml…」选的文件。
    func load(fileURL: URL) async {
        loadTask?.cancel()
        let token = UUID()
        loadToken = token

        currentMessage = nil
        currentInternetMessageID = nil
        currentHeader = nil
        translatedSubject = nil
        do {
            let data = try Data(contentsOf: fileURL)
            let headers = MIMEHeaders.parse(data)
            currentSubject = MIMEHeaders.decodeRFC2047(MIMEHeaders.value("subject", in: headers) ?? "")
            currentHeader = EmailHeaderMetadata.parse(
                rawFrom: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("from", in: headers) ?? ""),
                rawTo: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("to", in: headers) ?? ""),
                rawCc: MIMEHeaders.decodeRFC2047(MIMEHeaders.value("cc", in: headers) ?? ""),
                date: nil,
                messageID: nil
            )
            try await analyze(data: data, ignoringCache: true, token: token)
        } catch is CancellationError {
            // 被取代，静默丢弃
        } catch {
            guard loadToken == token else { return }
            state = .failed("读取失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 从 Mail 来的请求与轮询

    /// 处理 `mailingo://translate?id=xxx`。
    func handle(url: URL) {
        guard url.scheme == "mailingo",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = components.queryItems?.first(where: { $0.name == "id" })?.value,
              !id.isEmpty else { return }

        launchedMessageID = id
        markCurrentRequestHandled()
        Task { await load(messageID: id) }
    }

    func pollMailSelection() {
        mailFollowCoordinator.pollSelection()
    }

    func openAutomationSettings() {
        mailFollowCoordinator.openAutomationSettings()
    }

    func pollPendingRequest() {
        refreshCapturedMessages()
        upgradeToMoreCompleteVersionIfNeeded()

        guard let request = MessageStore.readPendingRequest(),
              request.nonce != lastHandledRequestNonce else { return }

        lastHandledRequestNonce = request.nonce
        MessageStore.clearPendingRequest()
        Task { await load(messageID: request.messageID) }
    }

    private func upgradeToMoreCompleteVersionIfNeeded() {
        guard let current = currentMessage,
              let internetMessageID = currentInternetMessageID,
              let best = MessageStore.mostComplete(forInternetMessageID: internetMessageID),
              best.id != current.id,
              best.byteCount > current.byteCount
        else { return }

        Task { await load(messageID: best.id) }
    }

    private func markCurrentRequestHandled() {
        lastHandledRequestNonce = MessageStore.readPendingRequest()?.nonce
        MessageStore.clearPendingRequest()
    }

    func refreshCapturedMessages(force: Bool = false) {
        let directory = SharedPaths.messages
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path)
        let stamp = attributes?[.modificationDate] as? Date

        if !force, let stamp, stamp == lastMessagesDirectoryStamp {
            return
        }
        lastMessagesDirectoryStamp = stamp
        capturedMessages = MessageStore.all()
    }

    // MARK: - 翻译

    private var effectiveEngine: TranslationEngine {
        if DeveloperMode.isOn {
            switch engineChoice {
            case .active: break
            case .marker: return MarkerTranslationEngine()
            case .identity: return IdentityTranslationEngine()
            }
        }
        switch translationEngineChoice {
        case .apple: return AppleTranslationEngine()
        case .llm: return LLMTranslationEngine(configuration: llmConfiguration)
        }
    }

    func developerModeDidChange() {
        restartTranslation()
    }

    func restartTranslation(ignoringCache: Bool = false) {
        translationTask?.cancel()
        guard let analysis else { return }

        let engine = effectiveEngine
        translationTask = Task { [weak self] in
            guard let self else { return }
            await self.translate(analysis: analysis, engine: engine, ignoringCache: ignoringCache)
        }
    }

    func retranslate() async {
        refreshCapturedMessages(force: true)
        guard let id = currentMessage?.id else {
            restartTranslation(ignoringCache: true)
            return
        }
        await load(messageID: id, ignoringCache: true)
    }

    private func translate(
        analysis: EmailAnalysis,
        engine: TranslationEngine,
        ignoringCache: Bool = false
    ) async {
        let token = UUID()
        runToken = token
        translatedSubject = nil
        let segments = analysis.segments
        let trimmedSubject = currentSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        let subjectSegment: TranslationSegment? = trimmedSubject.isEmpty ? nil : TranslationSegment(
            id: Self.subjectSegmentID,
            kind: .heading,
            sourceText: trimmedSubject,
            range: trimmedSubject.startIndex..<trimmedSubject.endIndex,
            coreRange: trimmedSubject.startIndex..<trimmedSubject.endIndex,
            ancestorTags: ["title"]
        )

        let bodySegments = engine.hasFullContext
            ? segments
            : segments.filter { !$0.isContextlessOrphan }
        let engineSegments = (subjectSegment.map { [$0] } ?? []) + bodySegments

        guard !engineSegments.isEmpty else {
            guard runToken == token else { return }
            guard let applied = try? await applyOffMainThread(translations: [:], to: analysis)
            else { return }
            inspection = applied
            translationStatus = .failed("这封邮件没有提取到可翻译的片段")
            return
        }

        // ── 同语种短路 ──────────────────────────────────────────
        if !ignoringCache,
           isShowingRealTranslation,
           LanguageDetector.isAlreadyTargetLanguage(
               segments: engineSegments,
               sourceLanguage: sourceLanguage,
               targetLanguage: targetLanguage
           ) {
            guard runToken == token else { return }
            trace.notice(
                "原文已是目标语言（\(self.targetLanguage.minimalIdentifier, privacy: .public)）→ 跳过翻译"
            )
            if inspection == nil,
               let applied = try? await applyOffMainThread(translations: [:], to: analysis) {
                guard runToken == token else { return }
                inspection = applied
            }
            translatedSubject = nil
            translationStatus = .idle
            cacheStatus = .skippedSameLanguage
            triggerAutoTranslateImages(token: token)
            return
        }

        // ── 查缓存 ──────────────────────────────────────────────
        let sourceHash = TranslationCache.contentHash(of: analysis.originalHTML)
        let messageKey = currentInternetMessageID.map(MIMEHeaders.normalizeMessageID) ?? sourceHash
        let cacheKey = CacheKey(
            messageKey: messageKey,
            sourceLanguage: sourceLanguage?.minimalIdentifier,
            targetLanguage: targetLanguage.minimalIdentifier,
            engineID: engine.id,
            pipelineVersion: CacheKey.currentPipelineVersion
        )

        if !ignoringCache,
           let cached = await TranslationCache.shared.lookup(cacheKey, sourceHash: sourceHash),
           !cached.isEmpty {
            guard let applied = try? await applyOffMainThread(translations: cached, to: analysis)
            else { return }
            guard runToken == token else { return }
            inspection = applied
            translatedSubject = cached[Self.subjectSegmentID]
            translationStatus = .idle
            cacheStatus = .hit
            triggerAutoTranslateImages(token: token)

            if let subjectSegment, cached[Self.subjectSegmentID] == nil {
                if let translatedOnlySubject = try? await engine.translate(
                    segments: [subjectSegment],
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    progress: { _, _ in }
                ),
                   let subjectText = translatedOnlySubject.first(where: { $0.id == Self.subjectSegmentID })?.targetText {
                    var updated = cached
                    updated[Self.subjectSegmentID] = subjectText
                    await TranslationCache.shared.store(cacheKey, sourceHash: sourceHash, translations: updated)
                    if runToken == token {
                        translatedSubject = subjectText
                    }
                }
            }
            return
        }
        cacheStatus = ignoringCache ? .bypassed : .missed
        translationStatus = .running(done: 0, total: engineSegments.count)

        do {
            let translated = try await engine.translate(
                segments: engineSegments,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                progress: { [weak self] done, total in
                    Task { @MainActor in
                        guard let self, self.runToken == token else { return }
                        self.translationStatus = .running(done: done, total: total)
                    }
                }
            )

            try Task.checkCancellation()
            guard runToken == token else {
                trace.notice("译文被丢弃：翻译期间发生了新的载入（不是同一封）")
                return
            }

            let translations = Dictionary(uniqueKeysWithValues: translated.map { ($0.id, $0.targetText) })
            await TranslationCache.shared.store(cacheKey, sourceHash: sourceHash, translations: translations)
            await TranslationCache.shared.purge(policy: AppPreferences.cachePolicy())
            guard runToken == token else { return }
            cacheStatus = .stored

            let applied = try await applyOffMainThread(translations: translations, to: analysis)
            guard runToken == token else { return }
            inspection = applied
            translatedSubject = translations[Self.subjectSegmentID]
            translationStatus = .idle
            triggerAutoTranslateImages(token: token)
        } catch is CancellationError {
            if runToken == token { translationStatus = .idle }
        } catch {
            guard runToken == token else { return }
            guard let applied = try? await applyOffMainThread(translations: [:], to: analysis)
            else { return }
            guard runToken == token else { return }
            inspection = applied
            translationStatus = .failed(Self.describe(error))
        }
    }

    private func triggerAutoTranslateImages(token: UUID) {
        imageCoordinator.maybeAutoTranslate(
            analysis: analysis,
            splicedHTML: inspection?.splicedHTML,
            targetLanguage: targetLanguage,
            expectedToken: token,
            currentRunToken: { [weak self] in self?.runToken ?? UUID() }
        )
    }

    // MARK: - 自检

    @discardableResult
    func runDiagnostics(allowDownloadTrigger: Bool) async -> TranslationDiagnostics.Report? {
        guard let analysis, !analysis.segments.isEmpty else { return nil }

        let report = await TranslationDiagnostics.probe(
            segments: analysis.segments,
            target: targetLanguage,
            engine: effectiveEngine,
            allowDownloadTrigger: allowDownloadTrigger
        )

        DiagnosticLog.append(report.text, label: "翻译链路自检（引擎：\(effectiveEngine.displayName)）")
        return report
    }

    // MARK: - 内部解析管线

    private func analyze(data: Data, ignoringCache: Bool = false, token: UUID) async throws {
        guard loadToken == token else { return }
        state = .loading

        let started = Date()
        trace.notice("解析开始 \(self.currentMessage?.id ?? "?", privacy: .public)（\(data.count / 1024) KB）")

        let analysis = try await analyzeOffMainThread(data)
        trace.notice("解析完成 \(self.currentMessage?.id ?? "?", privacy: .public)  用时 \(Int(Date().timeIntervalSince(started) * 1000)) ms")

        try Task.checkCancellation()
        guard loadToken == token else { return }

        let placeholder = try await applyOffMainThread(translations: [:], to: analysis)
        guard loadToken == token else { return }

        self.analysis = analysis
        self.sourceBytes = data.count
        self.inspection = placeholder
        self.state = .loaded
        imageCoordinator.reset()
        trace.notice("load 落地 \(self.currentMessage?.id ?? "?", privacy: .public) → 界面切到这一封")
        restartTranslation(ignoringCache: ignoringCache)
        imageCoordinator.restoreCached(
            analysis: analysis,
            splicedHTML: placeholder.splicedHTML,
            targetLanguage: targetLanguage,
            expectedLoadToken: token,
            currentLoadToken: { [weak self] in self?.loadToken ?? UUID() }
        )
    }

    private func analyzeOffMainThread(_ data: Data) async throws -> EmailAnalysis {
        let task = Task.detached(priority: .userInitiated) {
            try EmailInspector.analyze(rawMessage: data)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func applyOffMainThread(
        translations: [Int: String],
        to analysis: EmailAnalysis
    ) async throws -> EmailInspection {
        let task = Task.detached(priority: .userInitiated) {
            try EmailInspector.apply(translations: translations, to: analysis)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func describe(_ error: Error) -> String {
        if TranslationEngineError.isCancelledLanguagePackDownload(error) {
            return "语言包尚未安装，下载确认框被取消 —— 点「重试」，在系统弹窗里确认下载即可（只需一次）；也可以在 设置 → 翻译语言包 里提前安装。"
        }
        if let engineError = error as? TranslationEngineError {
            return engineError.description
        }
        return String(describing: error)
    }
}
