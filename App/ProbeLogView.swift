import AppKit
import SwiftUI

/// 开发者模式下的 Mail 扩展诊断看板。
///
/// 扩展是独立进程，不便直接挂断点；这里实时展示扩展日志与关键状态检查。
struct ProbeLogView: View {

    @State private var log = ""
    @State private var lastMessageSize: Int?
    @State private var lastRefresh = Date()
    @State private var returnNilEnabled = false

    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            checklist
            Divider()
            logView
        }
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mail 扩展诊断")
                .font(.headline)
            Text("查看扩展加载、邮件接收、横幅点击状态与运行日志。日志目录：\(ProbeLog.directory.path)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                Button("刷新", action: refresh)
                    .controlSize(.small)
                Button("打开日志目录") {
                    NSWorkspace.shared.open(ProbeLog.directory)
                }
                .controlSize(.small)
                Button("清空日志") {
                    ProbeLog.shared.clear()
                    refresh()
                }
                .controlSize(.small)
                Divider().frame(height: 14)
                Toggle("调试：返回空解码结果", isOn: Binding(
                    get: { returnNilEnabled },
                    set: { newValue in
                        setReturnNilFlag(newValue)
                        refresh()
                    }
                ))
                .font(.caption)
                .help("开启后 Mail 扩展的 decodedMessage 会返回 nil，用于对比排查。切换后无需重启 Mail，重新点击邮件即可生效。")
                Spacer()
                Text("更新于 \(lastRefresh.formatted(date: .omitted, time: .standard))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(16)
    }

    // MARK: - 诊断检查

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 6) {
            check(
                "扩展已被 Mail 加载",
                log.contains("MailingoMailExtension 已实例化"),
                "在 Mail → 设置 → 扩展中启用 Mailingo，并重启 Mail。"
            )
            check(
                "已收到邮件解码回调",
                log.contains("decodedMessage(forMessageData:) 被调用"),
                "在 Apple Mail 中打开一封普通邮件后返回查看。"
            )
            check(
                "横幅点击回调正常",
                log.contains("extensionViewController") || log.contains("primaryActionClicked"),
                "在 Mail 中点击邮件顶部的「翻译」横幅。"
            )
            check(
                "已保存原始 MIME 数据",
                (lastMessageSize ?? 0) > 64,
                lastMessageSize.map { "最近一封：\($0) 字节（\(ProbeLog.lastMessageURL.path)）" }
                    ?? "尚未收到邮件数据"
            )
        }
        .padding(16)
    }

    private func check(_ title: String, _ passed: Bool, _ hint: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: passed ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(passed ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: passed ? .semibold : .regular))
                if !passed {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - 日志

    private var logView: some View {
        ScrollView {
            Text(log.isEmpty ? "暂无日志记录" : log)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    // MARK: - 状态

    private var returnNilFlagURL: URL {
        ProbeLog.directory.appendingPathComponent("return-nil")
    }

    private func setReturnNilFlag(_ enabled: Bool) {
        if enabled {
            try? FileManager.default.createDirectory(at: ProbeLog.directory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: returnNilFlagURL.path, contents: nil)
        } else {
            try? FileManager.default.removeItem(at: returnNilFlagURL)
        }
    }

    private func refresh() {
        log = ProbeLog.shared.readLog()
        lastMessageSize = (try? Data(contentsOf: ProbeLog.lastMessageURL))?.count
        returnNilEnabled = FileManager.default.fileExists(atPath: returnNilFlagURL.path)
        lastRefresh = Date()
    }
}

#Preview {
    ProbeLogView()
}
