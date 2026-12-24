import AppKit
import ServiceManagement
import SwiftUI

/// 登录 Mac 时自动打开。开关状态以系统的登录项为准，不另存一份：用户也可能在「系统设置」里改动它。
@MainActor
final class LoginItem: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published private(set) var error: String?

    /// 直接用 `swift run` 运行时没有应用包，系统无法登记登录项。
    let isAvailable = Bundle.main.bundleURL.pathExtension == "app"

    func refresh() {
        let current = SMAppService.mainApp.status
        if current != status { status = current }
    }

    func setEnabled(_ enabled: Bool) {
        error = nil
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            // 被用户在系统设置里关掉时 register 也会报错，界面已单独说明该去哪里打开。
            if SMAppService.mainApp.status != .requiresApproval {
                self.error = "\(enabled ? "无法加入" : "无法移出")登录项：\(error.localizedDescription)"
            }
        }
        refresh()
    }
}

struct LoginItemCard: View {
    @StateObject private var item = LoginItem()

    var body: some View {
        LockgateCard(title: "开机启动", icon: "power") {
            Toggle("登录 Mac 时自动打开 Lockgate", isOn: Binding(get: { item.status == .enabled }, set: item.setEnabled))
                .disabled(!item.isAvailable)
            if item.status == .requiresApproval {
                HStack(spacing: 10) {
                    Text("系统设置里关闭了 Lockgate 的登录项，需要先在那里允许。")
                        .font(.caption).foregroundStyle(.orange)
                    Button("打开系统设置") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let error = item.error {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("自动打开后与手动打开相同，处于观察模式：保护不会自动启用，需要在「保护概览」里启用；已有锁定保留。此项立即生效。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { item.refresh() }
        // 从系统设置改完回来时更新开关。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in item.refresh() }
    }
}
