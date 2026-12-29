import SwiftUI

/// 设置窗口（菜单栏「Mailingo → 设置…」，⌘,）。
///
/// macOS 惯例：工具栏标签页分组 —— 通用 / 翻译 / 缓存，各页拆分在 `App/Settings/` 下独立维护。
struct SettingsView: View {

    /// 各页要和主窗口共用状态，所以拿的是同一个模型。
    @ObservedObject var model: InspectorModel

    var body: some View {
        TabView {
            MailLinkageSettingsView(model: model)
                .tabItem { Label("通用", systemImage: "gearshape") }

            TranslationSettingsView(model: model)
                .tabItem { Label("翻译", systemImage: "globe") }

            CacheSettingsView(model: model)
                .tabItem { Label("缓存", systemImage: "internaldrive") }
        }
        .frame(width: 480)
    }
}
