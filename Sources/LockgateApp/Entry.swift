import AppKit
import SwiftUI
import LockgateCore
import Darwin

@main
enum LockgateEntry {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains("--guarded-cli") {
            CLIEntry.run()
        } else {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.local.lockgate")
                .filter { $0.processIdentifier != getpid() }
            if let existing = others.first {
                existing.activate(options: [.activateIgnoringOtherApps])
                return
            }
            LockgateApp.main()
        }
    }
}

struct LockgateApp: App {
    @NSApplicationDelegateAdaptor(LockgateAppDelegate.self) private var appDelegate
    // 不用 @StateObject：App 本身不需要跟着模型刷新，否则模型每次变化都会让整个场景
    // （含主窗口的尺寸与布局）重新计算，窗口关着时也一样。需要状态的视图各自观察模型。
    private let model: LockgateModel
    /// 放在应用一级：开启多设备同步后，主窗口关着时也要继续在后台上传用量。
    private let usage = TokenUsageModel()
    /// 同样放在应用一级：主窗口关着时也按天检查更新，并在菜单栏里提示。
    private let updates: UpdateCenter
    private let navigation = MainNavigation()

    init() {
        let model = LockgateModel()
        let updates = UpdateCenter()
        updates.isProtecting = { model.state.enabled }
        updates.record = { model.record($0) }
        self.model = model
        self.updates = updates
        Task { updates.start() }
    }

    var body: some Scene {
        Window("Lockgate", id: "main") {
            LockgateView(model: model, usage: usage, updates: updates, navigation: navigation)
                .frame(minWidth: 980, minHeight: 720)
                .modifier(MainWindowReopenHandler(delegate: appDelegate))
                .onAppear {
                    appDelegate.stopForTermination = { await model.stopProtection() }
                }
        }
        .defaultSize(width: 1080, height: 800)
        .commands {
            CommandGroup(after: .appInfo) {
                UpdateMenuItem(center: updates, navigation: navigation)
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 Lockgate") { confirmQuit() }.keyboardShortcut("q")
            }
        }
        MenuBarExtra {
            MenuContents(model: model)
            Divider()
            UpdateMenuItem(center: updates, navigation: navigation)
            Button("退出并停止保护") { confirmQuit() }
        } label: {
            MenuBarLabel(model: model)
        }
    }

    private func confirmQuit() {
        if model.state.enabled {
            let alert = NSAlert()
            alert.messageText = "退出后将停止持续监控和急停保护"
            alert.informativeText = "当前 Claude 可以继续运行。异常锁定会保存，下次打开后仍需要手动恢复。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "退出并停止保护")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        NSApplication.shared.terminate(nil)
    }
}

/// 菜单栏图标单独观察模型：状态变化时只更新这一个小视图。
struct MenuBarLabel: View {
    @ObservedObject var model: LockgateModel
    var body: some View {
        Label(model.statusTitle, systemImage: model.state.lockedReason != nil ? "exclamationmark.triangle.fill" : "lock.fill")
    }
}

struct MenuContents: View {
    @ObservedObject var model: LockgateModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(model.statusTitle)
        Text(model.statusDetail)
        Divider()
        Text("网络：\(model.networkStatus.summary)")
        Text("进程：\(model.processStatus.summary)")
        Divider()
        Button("打开控制面板") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("检查并解除锁定") { model.recover() }
            .disabled(model.state.lockedReason == nil || !model.state.enabled)
    }
}

enum CLIEntry {
    static func run() {
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { semaphore.signal() }
            let store = StateStore()
            do {
                let original = try store.load()
                guard original.enabled, original.lockedReason == nil, original.settings.protectCLI,
                      Date().timeIntervalSince(original.heartbeat) < 8 else {
                    fail("守护应用未启用、已锁定或不在线。请在主窗口完成检查。")
                    return
                }
                let connection = LocalInspector.inspectConnection()
                guard let transport = connection.transport else {
                    fail("没有可确认的系统代理或隧道路径。")
                    return
                }
                let exits = await ExitInspector.inspect(transport: transport)
                let confirmed = LocalInspector.inspectConnection()
                let decision = LockgatePolicy.evaluate(settings: original.settings, local: confirmed.health, exits: exits)
                let current = try store.load()
                guard confirmed.transport == transport, current.settings == original.settings, current.permitsLaunch(decision),
                      let command = ProcessInspector.claudeCommand(settings: current.settings) else {
                    fail("代理或出口检查未通过，或保护状态已变化。Claude Code 未启动。")
                    return
                }
                let originalEnvironment = ProcessInfo.processInfo.environment
                let environment = transport.cliEnvironment(from: originalEnvironment)
                for key in originalEnvironment.keys where environment[key] == nil { unsetenv(key) }
                for (key, value) in environment where originalEnvironment[key] != value { setenv(key, value, 1) }
                print("保护检查通过，正在启动 Claude Code。")
                let strings = [command.path] + Array(CommandLine.arguments.dropFirst(2))
                let pointers = strings.map { strdup($0) } + [nil]
                defer { pointers.forEach { if let pointer = $0 { free(pointer) } } }
                command.path.withCString { executable in
                    pointers.withUnsafeBufferPointer { buffer in _ = execv(executable, buffer.baseAddress!) }
                }
                fail("无法执行 Claude Code。")
            } catch { fail("无法读取保护状态：\(error.localizedDescription)") }
        }
        _ = task
        semaphore.wait()
        Darwin.exit(1)
    }

    private static func fail(_ reason: String) {
        FileHandle.standardError.write(Data("启动被阻止：\(reason)\n".utf8))
    }
}
