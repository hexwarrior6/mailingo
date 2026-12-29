import AppKit
import Foundation
import MailIntegration
import os

/// 管理与 Apple Mail 的联动：邮件目录监听、AppleScript 选中项单飞轮询、
/// 手动切邮件抑制以及「随 Mail 阅读窗口关闭而退出」的防抖状态机。
@MainActor
final class MailFollowCoordinator {

    /// 「跟随 Mail 自动切换」的状态。
    enum Status: Equatable {
        case off
        /// 正在跟随，一切正常
        case following
        /// 瞬时状态：Mail 没开、没有阅读窗口、或选中的邮件还没同步过来
        case waiting(String)
        /// 需要用户在系统设置里授权「自动化」
        case permissionDenied
        case failed(String)
    }

    private(set) var status: Status = .off

    /// 这次会话里**见到过** Mail 的阅读窗口（防误关：从 Finder 翻旧邮件时 Mail 未开不应关窗）。
    private var hasSeenMailViewer = false
    /// 连续多少次轮询看到"没有阅读窗口"，用于防抖。
    private var noViewerStreak = 0
    private static let defaultNoViewerStreakThreshold = 3

    /// 单飞中的「问 Mail 选中了哪一封」查询。
    private var selectionQueryTask: Task<MailSelection, Error>?
    /// 邮件目录监听源（收到新邮件落盘时立即问一次 Mail，比定时器快）。
    private var messagesWatcher: DispatchSourceFileSystemObject?
    private var lastMessagesActivity = Date.distantPast
    /// 上一次从 Mail 读到的选中项，用来判断选择是否变化。
    private var lastMailSelectionID: String?
    /// 用户手动选过邮件之后先抑制自动跟随，直到 Mail 那边真正换了选中项。
    private var followSuppressed = false

    private let trace = Logger(subsystem: "com.zhuyuhao.Mailingo", category: "follow")

    var isFollowEnabled: () -> Bool = { false }
    var closesWithMail: () -> Bool = { true }
    var closesWithMailImmediately: () -> Bool = { false }
    var currentMessageID: () -> String? = { nil }
    var onStatusChange: ((Status) -> Void)?
    var onDirectoryActivity: (() -> Void)?
    var onLoadMessage: ((String) async -> Void)?

    private var noViewerStreakThreshold: Int {
        closesWithMailImmediately() ? 1 : Self.defaultNoViewerStreakThreshold
    }

    // MARK: - 生命周期与开关回调

    func startWatchingMessagesDirectory() {
        let directory = SharedPaths.messages
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // O_EVTONLY：只监听事件、不要读权限，也不会阻止卷被卸载
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.messagesDirectoryDidChange() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        messagesWatcher = source
    }

    func followPreferenceChanged(enabled: Bool) {
        if enabled {
            lastMailSelectionID = nil
            followSuppressed = false
            pollSelection()
        } else {
            updateStatus(.off)
        }
    }

    func resetNoViewerStreak() {
        noViewerStreak = 0
    }

    func suppressUntilSelectionChanges() {
        followSuppressed = true
    }

    /// 打开「系统设置 → 隐私与安全性 → 自动化」，引导用户授权。
    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 轮询与状态机

    /// 查询 Mail 当前选中的是哪一封，需要的话切过去（单飞：上一拍未返回则跳过）。
    func pollSelection() {
        guard isFollowEnabled() else { return }

        guard selectionQueryTask == nil else {
            trace.notice("上一次查询还没回来 → 跳过这一拍（跟随可能因此变慢）")
            return
        }

        let query = Task { try await MailSelectionMonitor.shared.currentSelection() }
        selectionQueryTask = query

        Task { [weak self] in
            guard let self else { return }

            let outcome: Result<MailSelection, Error>
            do {
                outcome = .success(try await query.value)
            } catch {
                outcome = .failure(error)
            }

            // 查询一结束就放开槽位，不让后续载入阻塞下一拍轮询
            self.selectionQueryTask = nil
            await self.handleSelectionOutcome(outcome)
        }
    }

    private func messagesDirectoryDidChange() {
        // 限流：Mail 打开会话时会连解多封，0.2s 内合并为一次查询
        let now = Date()
        guard now.timeIntervalSince(lastMessagesActivity) > 0.2 else { return }
        lastMessagesActivity = now
        trace.notice("邮件目录有动静 → 立刻问 Mail 选中了哪一封")

        onDirectoryActivity?()
        pollSelection()
    }

    private func handleSelectionOutcome(_ outcome: Result<MailSelection, Error>) async {
        guard isFollowEnabled() else { return }

        switch outcome {
        case .success(let selection):
            hasSeenMailViewer = true
            noViewerStreak = 0

            if selection.internetMessageID != lastMailSelectionID {
                lastMailSelectionID = selection.internetMessageID
                followSuppressed = false
            }

            guard !followSuppressed else {
                updateStatus(.following)
                trace.debug("跟随被抑制（用户手动选过）→ 这次不切")
                return
            }

            guard let message = MessageStore.message(
                matchingInternetMessageID: selection.internetMessageID
            ) else {
                updateStatus(.waiting("Mail 选中的邮件还没同步过来…"))
                return
            }

            updateStatus(.following)
            guard message.id != currentMessageID() else { return }
            await onLoadMessage?(message.id)

        case .failure(let error):
            guard let selectionError = error as? MailSelectionError else {
                updateStatus(.failed(String(describing: error)))
                return
            }
            switch selectionError {
            case .automationDenied:
                noViewerStreak = 0
                updateStatus(.permissionDenied)

            case .noViewer, .mailNotRunning:
                // 先判要不要收摊，避免窗口关闭动画期间闪一下「等待」提示
                if mailViewerShouldClose() {
                    closeForMailViewerGone()
                    return
                }
                updateStatus(.waiting(selectionError.description))

            default:
                noViewerStreak = 0
                let target: Status = selectionError.isTransient
                    ? .waiting(selectionError.description)
                    : .failed(selectionError.description)
                updateStatus(target)
            }
        }
    }

    private func mailViewerShouldClose() -> Bool {
        guard closesWithMail(), hasSeenMailViewer else { return false }
        noViewerStreak += 1
        return noViewerStreak >= noViewerStreakThreshold
    }

    private func closeForMailViewerGone() {
        let threshold = noViewerStreakThreshold
        noViewerStreak = 0
        hasSeenMailViewer = false
        trace.notice("Mail 的阅读窗口关掉了（确认 \(threshold) 次）→ 关闭本窗口")
        NotificationCenter.default.post(name: .mailingoCloseMainWindow, object: nil)
    }

    private func updateStatus(_ next: Status) {
        guard status != next else { return }
        status = next
        onStatusChange?(next)
    }
}
