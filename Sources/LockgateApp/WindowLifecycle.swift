import AppKit
import SwiftUI

/// 是否在 Dock 栏显示图标。关闭后应用只留在菜单栏，主窗口从菜单栏的「打开控制面板」打开。
/// 属于界面偏好，与保护规则无关，所以存在 UserDefaults 里，修改后立即生效。
enum DockVisibility {
    static let defaultsKey = "showInDock"

    static var isEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: defaultsKey) == nil || defaults.bool(forKey: defaultsKey)
    }

    @MainActor
    static func apply(_ showInDock: Bool) {
        let policy: NSApplication.ActivationPolicy = showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        // 切换后系统会让应用退到后台；重新置前，避免正在操作的窗口被其他应用盖住。
        DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true) }
    }
}

/// 从菜单打开主窗口时要显示哪一页。窗口可能还没打开，所以先记下来，由主窗口取走。
@MainActor
final class MainNavigation: ObservableObject {
    @Published var requested: Page?
}

@MainActor
final class LockgateAppDelegate: NSObject, NSApplicationDelegate {
    var openMainWindow: (() -> Void)?
    var stopForTermination: (() async -> Bool)?
    private var terminating = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        if !DockVisibility.isEnabled { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 不在 Dock 显示时应用不会自动置前，启动时的主窗口可能被其他窗口盖住。
        if !DockVisibility.isEnabled { NSApp.activate(ignoringOtherApps: true) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let stopForTermination else { return .terminateNow }
        guard !terminating else { return .terminateCancel }
        terminating = true
        Task {
            let stopped = await stopForTermination()
            terminating = false
            sender.reply(toApplicationShouldTerminate: stopped)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let openMainWindow else { return true }
        openMainWindow()
        sender.activate(ignoringOtherApps: true)
        return false
    }
}

struct MainWindowReopenHandler: ViewModifier {
    let delegate: LockgateAppDelegate
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            delegate.openMainWindow = { openWindow(id: "main") }
        }
    }
}
