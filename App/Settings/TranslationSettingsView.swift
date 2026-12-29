import AppKit
import EmailCore
import SwiftUI
import Translation
import TranslationCore

/// 翻译设置：文本翻译引擎（Apple 系统翻译语言包 / OpenAI 兼容大模型）与图片翻译服务。
struct TranslationSettingsView: View {

    @ObservedObject var model: InspectorModel

    var body: some View {
        Form {
            Section {
                // 扁平分段子标签：**点哪个就把翻译引擎设成哪个**
                Picker("", selection: $model.translationEngineChoice) {
                    Text("Apple 翻译").tag(InspectorModel.TranslationEngineChoice.apple)
                    Text("大模型翻译").tag(InspectorModel.TranslationEngineChoice.llm)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch model.translationEngineChoice {
                case .apple:
                    applePane
                case .llm:
                    llmPane
                }
            } header: {
                Text("文本翻译")
            } footer: {
                Text(translationFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            imageTranslationSection
        }
        .formStyle(.grouped)
        .task {
            llmAPIKeyDraft = KeychainStore.mailingo.get(AppPreferences.llmAPIKeyAccount) ?? ""
            imgtransSecretKeyDraft = KeychainStore.mailingo.get(AppPreferences.imgtransSecretKeyAccount) ?? ""
            baiduAPIKeyDraft = KeychainStore.mailingo.get(AppPreferences.baiduSecretKeyAccount) ?? ""
            await refreshPacks()
        }
        .onChange(of: model.translationStatus) { oldValue, newValue in
            let wasBusy: Bool = {
                if case .running = oldValue { return true }
                return false
            }()
            if wasBusy, case .idle = newValue {
                Task { await refreshPacks() }
            }
        }
    }

    private var translationFooter: String {
        switch model.translationEngineChoice {
        case .apple:
            return "语言包下载会弹出系统确认框；删除语言包没有系统接口，只能到系统设置操作。"
        case .llm:
            return "任何 OpenAI 兼容接口都能接。选用后邮件正文会发送给所配置的服务商；API Key 只存本机钥匙串。"
        }
    }

    // MARK: - Apple 翻译子页（语言包管理）

    @State private var isShowingLanguageManager = false

    private struct LanguageRow: Identifiable {
        let language: Locale.Language
        let status: LanguageAvailability.Status

        var id: String { language.minimalIdentifier }
    }

    @State private var languageRows: [LanguageRow] = []
    @State private var downloadingID: String?
    @State private var packsMessage: String?

    private var applePane: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语言包已装齐的语种可直接翻译；缺的会在这里下载。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button("管理语言包…") {
                    Task { await refreshPacks() }
                    isShowingLanguageManager = true
                }
                .popover(isPresented: $isShowingLanguageManager, arrowEdge: .bottom) {
                    languageManagerPopover
                }

                Spacer()
            }

            if let installedSummary {
                Text(installedSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var languageManagerPopover: some View {
        VStack(spacing: 0) {
            HStack {
                Text("语言包").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("刷新") {
                    Task { await refreshPacks() }
                }
                .disabled(downloadingID != nil)
                .controlSize(.small)
                Button("在系统设置中打开…") { openSystemLanguageSettings() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()

            if languageRows.isEmpty {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                .padding(.vertical, 24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(languageRows) { row in
                            packRow(row)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                            Divider()
                                .padding(.horizontal, 10)
                        }
                    }
                }
                .frame(width: 300, height: 340)
            }

            if let packsMessage {
                Divider()
                Text(packsMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var installedSummary: String? {
        guard !languageRows.isEmpty else { return nil }
        let installed = languageRows.filter { $0.status == .installed }.count
        let total = languageRows.filter { $0.status != .unsupported }.count
        return "已下载 \(installed) / 共 \(total) 种语言"
    }

    private func packRow(_ row: LanguageRow) -> some View {
        HStack {
            Text(TranslationLanguages.displayName(for: row.language))
            Spacer()
            switch row.status {
            case .installed:
                Text("已下载")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .supported:
                if downloadingID == row.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button("下载") {
                        Task { await download(row) }
                    }
                    .controlSize(.small)
                }
            case .unsupported:
                EmptyView()
            }
        }
    }

    private func refreshPacks() async {
        await model.refreshSupportedLanguages()
        let availability = LanguageAvailability()
        var rows: [LanguageRow] = []
        for language in model.supportedLanguages {
            let status = await availability.status(from: language, to: nil)
            rows.append(LanguageRow(language: language, status: status))
        }
        languageRows = rows
    }

    private func download(_ row: LanguageRow) async {
        downloadingID = row.id
        defer { downloadingID = nil }

        let availability = LanguageAvailability()
        let current = await availability.status(from: row.language, to: nil)
        if current == .installed {
            packsMessage = "「\(TranslationLanguages.displayName(for: row.language))」已经安装过，无需重复下载。"
            await refreshPacks()
            return
        }
        guard current == .supported else {
            packsMessage = "系统不支持下载「\(TranslationLanguages.displayName(for: row.language))」的语言包。"
            await refreshPacks()
            return
        }

        let partner = languageRows
            .first { $0.status == .installed && $0.language != row.language }?
            .language ?? model.targetLanguage

        do {
            try await AppleTranslationEngine().prepare(source: row.language, target: partner)
            packsMessage = "已安装「\(TranslationLanguages.displayName(for: row.language))」。"
        } catch {
            if TranslationEngineError.isCancelledLanguagePackDownload(error) {
                packsMessage = "已取消 —— 「\(TranslationLanguages.displayName(for: row.language))」语言包尚未安装，翻译时选到它会再次弹出下载确认框。"
            } else {
                packsMessage = "下载未完成：\((error as? TranslationEngineError)?.description ?? error.localizedDescription)"
            }
        }
        await refreshPacks()
    }

    private func openSystemLanguageSettings() {
        let deepLink = "x-apple.systempreferences:com.apple.Localization-Settings.extension?translation"
        if let url = URL(string: deepLink), NSWorkspace.shared.open(url) { return }
        _ = NSWorkspace.shared.open(URL(string: "x-apple.systempreferences://")!)
    }

    // MARK: - 大模型翻译子页

    @AppStorage(AppPreferences.llmBaseURLKey) private var llmBaseURL = ""
    @AppStorage(AppPreferences.llmModelKey) private var llmModel = ""
    @AppStorage(AppPreferences.llmThinkingEnabledKey) private var llmThinkingEnabled = false
    @State private var llmAPIKeyDraft = ""
    @State private var llmMessage: String?
    @State private var isTestingConnection = false

    private var llmPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Base URL", text: $llmBaseURL, prompt: Text("留空默认 https://api.deepseek.com"))
                .autocorrectionDisabled()
            TextField("模型", text: $llmModel, prompt: Text("留空默认 deepseek-flash"))
                .autocorrectionDisabled()
            SecureField("API Key", text: $llmAPIKeyDraft, prompt: Text("sk-xxxxxxxxxxxxxxxxxxxxxxxx"))
                .onChange(of: llmAPIKeyDraft) { _, newValue in
                    KeychainStore.mailingo.set(
                        newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                        for: AppPreferences.llmAPIKeyAccount
                    )
                }

            Toggle("启用思考（推理）", isOn: $llmThinkingEnabled)
            Text(llmThinkingEnabled
                 ? "已开启：向支持推理的模型请求启用思考，译文语境可能更准，但耗时和 token 消耗会增加；不支持该参数的模型会自动忽略。"
                 : "已关闭（推荐）：向支持推理的模型请求关闭思考，加快翻译速度并节省 token；不支持关闭思考的模型会自动回退。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("测试连接") {
                    Task { await testLLMConnection() }
                }
                .disabled(isTestingConnection)
                if isTestingConnection {
                    ProgressView().controlSize(.small)
                }
                Spacer()
            }

            if let llmMessage {
                Text(llmMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func testLLMConnection() async {
        isTestingConnection = true
        defer { isTestingConnection = false }
        do {
            let engine = LLMTranslationEngine(configuration: model.llmConfiguration)
            let reply = try await engine.verifyConnection()
            llmMessage = "✅ 连接成功 —— 模型回复：\(reply)"
        } catch {
            llmMessage = "❌ 连接失败：\((error as? TranslationEngineError)?.description ?? error.localizedDescription)"
        }
    }

    // MARK: - 图片翻译（腾讯云 / 百度翻译）

    @AppStorage(AppPreferences.imgtransSecretIDKey) private var imgtransSecretID = ""
    @State private var imgtransSecretKeyDraft = ""
    @AppStorage(AppPreferences.imgtransVendorKey) private var imgtransVendor = "tencent"
    @AppStorage(AppPreferences.baiduAppIDKey) private var baiduAppID = ""
    @State private var baiduAPIKeyDraft = ""
    @AppStorage(AppPreferences.autoTranslateImagesKey) private var autoTranslateImages = false

    private var imageTranslationSection: some View {
        Section {
            Picker("服务商", selection: $imgtransVendor) {
                Text("腾讯云（语种多）").tag("tencent")
                Text("百度翻译（每月 1000 次免费）").tag("baidu")
            }

            if imgtransVendor == "tencent" {
                TextField("SecretId", text: $imgtransSecretID, prompt: Text("AKIDxxxxxxxxxxxxxxxxxxxxxxxx"))
                    .autocorrectionDisabled()
                SecureField("SecretKey", text: $imgtransSecretKeyDraft, prompt: Text("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"))
                    .onChange(of: imgtransSecretKeyDraft) { _, newValue in
                        KeychainStore.mailingo.set(
                            newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                            for: AppPreferences.imgtransSecretKeyAccount
                        )
                    }
            } else {
                TextField("APP ID", text: $baiduAppID, prompt: Text("开发者后台的 APP ID"))
                    .autocorrectionDisabled()
                SecureField("API Key（密钥，存入钥匙串）", text: $baiduAPIKeyDraft, prompt: Text("粘贴控制台的 API Key"))
                    .onChange(of: baiduAPIKeyDraft) { _, newValue in
                        KeychainStore.mailingo.set(
                            newValue.trimmingCharacters(in: .whitespacesAndNewlines),
                            for: AppPreferences.baiduSecretKeyAccount
                        )
                    }
            }

            Toggle("图片自动翻译（默认悬停图片右下角点「译此图」）", isOn: $autoTranslateImages)
        } header: {
            Text("图片翻译")
        } footer: {
            Text(imageTranslationFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var imageTranslationFooter: String {
        let common = "两者都是「识别 + 翻译 + 渲染回整图」。打开自动翻译后，每封邮件的图片会自动逐张翻译（腾讯限频 1 次/秒）。失败原因会显示在主窗口的状态横幅上。"
        if imgtransVendor == "baidu" {
            return "百度翻译图片翻译 V2.0：每月 1000 次免费，超出按次计费。支持 20 种语种（无繁体中文 / 阿拉伯语等，遇到不支持的语种可在上方切换腾讯云）。APP ID 在「开发者信息」页，API Key 在「API Keys」页创建；两者必须来自同一账号且配对使用。" + common
        }
        return "腾讯云端到端图片翻译（lite 档）：支持 18 种语言，每月有免费额度，超出按次计费。SecretId / SecretKey 在腾讯云控制台「访问管理 → API 密钥」里创建。" + common
    }
}
