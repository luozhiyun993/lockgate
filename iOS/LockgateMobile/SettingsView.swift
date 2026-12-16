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
    @EnvironmentObject private var probe: ExitProbeModel
    /// 正在为「使用当前出口」重新检测。
    @State private var fillingPin = false
    @State private var pinNotice: String?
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
                    HStack {
                        TextField("例如 JP，留空不比较", text: $settings.targetCountry)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .onChange(of: settings.targetCountry) { _, value in
                                let cleaned = String(value.uppercased().filter { $0.isASCII && $0.isLetter }.prefix(2))
                                if cleaned != value { settings.targetCountry = cleaned }
                            }
                        Menu("常用地区") {
                            ForEach(["JP", "US", "SG", "GB", "DE", "CA", "AU", "KR", "TW"], id: \.self) { code in
                                Button("\(flag(code)) \(code)") { settings.targetCountry = code }
                            }
                        }
                    }
                } header: {
                    Text("目标地区")
                } footer: {
                    Text("填写两位国家或地区代码后，「出口检测」里地区不符的出口会标红。地区来自 Cloudflare trace，可能有误差。")
                }
                pinSection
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

    /// 指定出口 IP：与 Mac 版「出口与规则」里的同名设置一致，改动立即生效。
    private var pinSection: some View {
        Section {
            Toggle("启用严格 IP 匹配", isOn: $settings.pinEnabled).disabled(fillingPin)
            TextField("例如 203.0.113.10", text: $settings.pinnedIP)
                .font(.system(.body, design: .monospaced))
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                // 「使用当前出口」检测期间不让改：检测结果会覆盖这里的内容。
                .disabled(!settings.pinEnabled || fillingPin)
                .foregroundStyle(settings.pinEnabled ? Color.primary : Color.secondary)
            Button {
                Task { await useCurrentExit() }
            } label: {
                HStack {
                    Text("使用当前出口")
                    if fillingPin {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(fillingPin)
            if let error = settings.pinError {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
            if let pinNotice {
                Text(pinNotice).font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("指定出口 IP")
        } footer: {
            Text("未启用时只按目标地区判断。启用后，访问 \(ExitInspector.referenceHosts.joined(separator: "、")) 时的出口地址都必须与这里一致，否则「出口检测」标为不符合规则。「使用当前出口」会重新检测这几个域名，全部测到且是同一个出口时才填入。iOS 版只提示，不会急停。")
        }
        .onChange(of: settings.pinnedIP) { _, _ in pinNotice = nil }
    }

    /// 现测一遍各参考域名，把出口填为指定出口并启用。只在每个参考域名都测到、而且是同一个地址时才填：
    /// 固定成其中一个，别的域名就一定不符；没测全就填，等于固定了一个没核实过的地址。
    private func useCurrentExit() async {
        fillingPin = true
        defer { fillingPin = false }
        let observed = await probe.freshReferenceExits()
        let addresses = Set(observed.map(\.observation.ip))
        guard let first = observed.first else {
            pinNotice = "没有测到当前出口：网络不通或检测超时。"
            return
        }
        guard observed.count == ExitInspector.referenceHosts.count else {
            pinNotice = "有参考域名没测到，无法确认它们走的是同一个出口。"
            return
        }
        guard addresses.count == 1 else {
            pinNotice = Set(addresses.map { $0.contains(":") }).count > 1
                ? "各参考域名有的走 IPv4、有的走 IPv6，无法固定为一个 IP。"
                : "各参考域名现在走的不是同一个出口，无法固定为一个 IP。"
            return
        }
        settings.pinnedIP = first.observation.ip
        settings.pinEnabled = true
        pinNotice = nil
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
