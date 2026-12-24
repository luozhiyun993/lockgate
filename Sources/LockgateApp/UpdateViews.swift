import SwiftUI

/// 「通用」页的软件更新卡片。
struct UpdateCard: View {
    @ObservedObject var center: UpdateCenter
    /// 保护是否正在运行：运行时安装前说明重启的影响。
    let protecting: Bool

    var body: some View {
        LockgateCard(title: "软件更新", icon: "arrow.down.circle") {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    Text("当前版本 \(UpdateCenter.currentVersion)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                controls
            }
            if case .failed(let message) = center.phase {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if center.phase == .downloading || center.phase == .extracting {
                ProgressView(value: center.progress).progressViewStyle(.linear)
            }
            if center.hasUpdate, let notes = center.releaseNotes {
                Text(notes).font(.system(size: 12)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
            }
            if center.hasUpdate, protecting {
                Text("保护正在运行。安装需要重启 Lockgate：重启期间没有保护，重启后为观察模式，需要重新启用保护；已有锁定保留。")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if center.phase == .ready {
                Text("也可以先不重启：退出 Lockgate 后会自动完成安装。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Toggle("每天自动检查更新", isOn: Binding(get: { center.automatic }, set: center.setAutomatic))
                    .disabled(!center.isAvailable)
                Spacer()
                Link("版本记录", destination: UpdateCenter.releasesPage).font(.caption)
            }
            Text(center.isAvailable
                 ? "从 GitHub 获取版本信息，请求里只有应用名、版本号和系统语言。发现新版本只提示，不会自动下载或安装；安装包校验签名后才会替换当前应用。"
                 : "当前直接运行的是开发版，没有应用包，不能检查更新。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var version: String { center.newVersion ?? "新版本" }

    private var title: String {
        switch center.phase {
        case .idle:
            if center.lastCheckFailed { return center.automatic ? "上次检查失败，稍后会自动重试" : "上次检查失败" }
            return center.lastCheck.map { "上次检查 \($0.formatted(date: .numeric, time: .shortened))" } ?? "尚未检查更新"
        case .checking: return "正在检查更新…"
        case .current: return "已是最新版本"
        case .available: return "发现新版本 \(version)"
        case .downloading: return "正在下载 \(version)…"
        case .extracting: return "正在校验并准备 \(version)…"
        case .ready: return "\(version) 已下载，可以安装"
        case .waitingForQuit: return "\(version) 将在退出 Lockgate 后安装"
        case .installing: return "正在安装 \(version)，应用即将重启…"
        case .failed: return "更新未完成"
        }
    }

    @ViewBuilder private var controls: some View {
        switch center.phase {
        case .idle, .current, .failed:
            Button("检查更新") { center.check() }.disabled(!center.canCheck)
        case .checking:
            ProgressView().controlSize(.small)
            Button("取消") { center.postpone() }
        case .available:
            Button("稍后") { center.postpone() }
            Button(protecting ? "下载更新" : "更新并重启") { center.install() }.buttonStyle(.borderedProminent)
        case .downloading:
            Button("取消") { center.postpone() }
        case .extracting:
            EmptyView()
        case .ready:
            Button("退出时再安装") { center.postpone() }
            Button("安装并重启") { center.install() }.buttonStyle(.borderedProminent)
        case .waitingForQuit:
            Button("现在安装并重启") { center.install() }
        case .installing:
            if center.canRetryRestart {
                Button("重试重启") { center.retryRestart() }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// 侧栏里的新版本提示，没有新版本时不占位置。
struct UpdateBadge: View {
    @ObservedObject var center: UpdateCenter
    let action: () -> Void

    var body: some View {
        if center.hasUpdate {
            Button(action: action) {
                Label("新版本 \(center.newVersion ?? "")", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .foregroundStyle(.tint)
                    .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

/// 应用菜单和菜单栏里的「检查更新」：打开「通用」页并开始检查，结果显示在那里。
struct UpdateMenuItem: View {
    @ObservedObject var center: UpdateCenter
    let navigation: MainNavigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(center.hasUpdate ? "更新到 \(center.newVersion ?? "新版本")…" : "检查更新…") {
            navigation.requested = .general
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
            center.check()
        }
    }
}
