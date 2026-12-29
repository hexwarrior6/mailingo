import SwiftUI

/// 通用设置：与 Apple Mail 的显隐联动与自动关窗策略。
struct MailLinkageSettingsView: View {

    @ObservedObject var model: InspectorModel

    @AppStorage(MailActivationFollower.enabledKey)
    private var followsMailActivation = false

    var body: some View {
        Form {
            Section {
                Toggle("跟随 Mail 一起显示 / 隐藏", isOn: $followsMailActivation)
                Text("Mail 被隐藏（右键 Dock 图标 → 隐藏，或 ⌘H）→ 我们也隐藏；"
                     + "Mail 重新显示 → 我们也显示并提到最前。\n"
                     + "提窗时**不抢键盘焦点**，Mail 仍是活动 App，照常能打字滚动。\n"
                     + "只跟随「隐藏」，不跟随「切到别的 App」—— 后者会把窗口在你查资料时收走。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Mail 关掉阅读窗口时，同时关闭 Mailingo", isOn: $model.closesWithMail)
                    .disabled(!model.followsMailSelection)

                Text(model.followsMailSelection
                     ? "窗口关掉后 App 会一并退出，下次从 Mail 的横幅重新唤起。"
                     : "需要先在主窗口打开「跟随 Mail」—— 检测信号来自它的轮询。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.closesWithMail {
                    Toggle("立即关闭，不等确认", isOn: $model.closesWithMailImmediately)
                        .disabled(!model.followsMailSelection)

                    Text(model.closesWithMailImmediately
                         ? "识别到 Mail 的阅读窗口没了就立刻关。万一 Mail 一时报不出窗口，Mailingo 会当场消失。"
                         : "默认会连续确认约 1.5 秒，避免 Mail 一瞬间报不出窗口就把 Mailingo 收掉。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("跟 Mail 联动")
            }
        }
        .formStyle(.grouped)
    }
}
