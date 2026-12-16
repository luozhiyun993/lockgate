import SwiftUI

@main
struct LockgateMobileApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var probe = ExitProbeModel()
    @StateObject private var usage = UsageModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .environmentObject(probe)
                .environmentObject(usage)
        }
    }
}

enum AppTab: Hashable {
    case exit, usage, settings
}

struct RootView: View {
    @State private var tab: AppTab = {
        #if DEBUG
        // 调试构建可以用启动参数指定打开的页面：`-debugInitialTab usage` 或 `settings`。
        switch UserDefaults.standard.string(forKey: "debugInitialTab") {
        case "usage": return .usage
        case "settings": return .settings
        default: break
        }
        #endif
        return .exit
    }()

    var body: some View {
        TabView(selection: $tab) {
            ExitProbeView()
                .tabItem { Label("出口检测", systemImage: "globe.asia.australia") }
                .tag(AppTab.exit)
            UsageView(openSettings: { tab = .settings })
                .tabItem { Label("Token 用量", systemImage: "chart.bar") }
                .tag(AppTab.usage)
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
    }
}
