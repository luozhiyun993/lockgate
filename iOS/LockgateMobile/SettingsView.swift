import SwiftUI
import LockgateCore

struct SettingsView: View {
    private enum Check: Equatable {
        case idle
        case testing
        case connected
        case failed(String)
    }

    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var usage: UsageModel
    @State private var address = ""
    @State private var token = ""
    @State private var check: Check = .idle
    @State private var removing: SyncedDevice?
    @State private var removalError: String?
    @State private var confirmingDisconnect = false
    @State private var loaded = false

    private var changed: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines) != settings.serverAddress
            || token.trimmingCharacters(in: .whitespacesAndNewlines) != settings.token
    }

    var body: some View {
        NavigationStack {
            Form {
                serverSection
                if settings.server != nil { devicesSection }
                Section {
                    TextField("例如 JP，留空不比较", text: $settings.targetCountry)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onChange(of: settings.targetCountry) { _, value in
                            let cleaned = String(value.uppercased().filter { $0.isASCII && $0.isLetter }.prefix(2))
                            if cleaned != value { settings.targetCountry = cleaned }
                        }
                } header: {
                    Text("目标地区")
                } footer: {
                    Text("填写两位国家或地区代码后，「出口检测」里地区不符的出口会标红。地区来自 Cloudflare trace，可能有误差。")
                }
                Section {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版")
                } header: {
                    Text("关于")
                } footer: {
                    Text("iOS 版只做出口检测和用量查看，不含 Mac 版的启动门禁与急停。出口检测直接从本机发出请求；用量只从你自己部署的服务端读取。")
                }
            }
            .navigationTitle("设置")
            .onAppear {
                // 只在第一次显示时填入已保存的值；之后切换页面不覆盖还没保存的输入。
                guard !loaded else { return }
                loaded = true
                address = settings.serverAddress
                token = settings.token
            }
            .onChange(of: address) { _, _ in clearCheck() }
            .onChange(of: token) { _, _ in clearCheck() }
            // 用 presenting 把要删除的机器直接交给按钮：按钮动作执行时 `removing` 可能已经被置空。
            .confirmationDialog("从服务端删除「\(removing?.name ?? "")」的用量？", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { target in
                Button("删除这台机器的记录", role: .destructive) {
                    guard let server = settings.server else { return }
                    Task { removalError = await usage.delete(target, server: server) }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("只删除服务端保存的记录，不影响那台 Mac 本机的统计。那台 Mac 如果仍开着同步，会在下次同步时重新上传。")
            }
            .confirmationDialog("断开服务端？", isPresented: $confirmingDisconnect, titleVisibility: .visible) {
                Button("断开并清除令牌", role: .destructive) {
                    settings.removeServer()
                    address = ""
                    token = ""
                    check = .idle
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会从这台设备上清除服务端地址和访问令牌，服务端上的用量不受影响。")
            }
        }
    }

    private var serverSection: some View {
        Section {
            TextField("https://usage.example.com", text: $address)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("访问令牌", text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                Task { await saveAndTest() }
            } label: {
                HStack {
                    Text(changed ? "保存并测试连接" : "测试连接")
                    Spacer()
                    switch check {
                    case .idle: EmptyView()
                    case .testing: ProgressView()
                    case .connected: Label("已连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            .disabled(check == .testing || address.trimmingCharacters(in: .whitespaces).isEmpty)
            if case .failed(let reason) = check {
                Text(reason).font(.footnote).foregroundStyle(.orange)
            }
            if settings.server != nil {
                Button("断开服务端", role: .destructive) { confirmingDisconnect = true }
            }
        } header: {
            Text("用量服务端")
        } footer: {
            Text("填写你自己部署的 Lockgate 用量服务端，以及启动它时设置的访问令牌；各台 Mac 在「Token 用量」页底部的「多设备同步」里填同一组地址和令牌。令牌保存在本机钥匙串。")
        }
    }

    private var devicesSection: some View {
        Section {
            if let failure = usage.failure {
                Label("读取失败：\(failure)", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            } else if usage.devices.isEmpty {
                Text(usage.loading ? "正在读取…" : "还没有 Mac 上传用量。").foregroundStyle(.secondary)
            }
            ForEach(usage.devices) { device in
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name)
                    Text((device.updated.map { "上次同步 \($0.formatted(.relative(presentation: .named)))" } ?? "尚未同步")
                         + " · 已有 \(device.days.count) 天的记录")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .swipeActions {
                    // 不用 destructive 角色：那样这一行会在确认之前就先滑走。
                    Button("删除") {
                        removalError = nil
                        removing = device
                    }
                    .tint(.red)
                }
            }
            if let removalError {
                Text("删除失败：\(removalError)").font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("已同步的 Mac")
        } footer: {
            if !usage.devices.isEmpty { Text("向左滑动可以从服务端删除不再使用的机器。") }
        }
        .task(id: settings.server) { await usage.refresh(server: settings.server) }
    }

    /// 改了输入后，上一次的「已连接」或失败原因不再对应当前内容。
    private func clearCheck() {
        if check != .testing, changed { check = .idle }
    }

    private func saveAndTest() async {
        if let error = settings.saveServer(address: address, token: token) {
            check = .failed(error)
            return
        }
        address = settings.serverAddress
        token = settings.token
        guard let server = settings.server else { return }
        check = .testing
        do {
            try await UsageSyncClient(server: server).ping()
            check = .connected
            await usage.refresh(server: server)
        } catch {
            check = .failed(error.localizedDescription)
        }
    }
}
