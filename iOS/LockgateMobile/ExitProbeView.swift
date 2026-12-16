import SwiftUI
import LockgateCore

struct ExitProbeView: View {
    @EnvironmentObject private var model: ExitProbeModel
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding = false
    @State private var notice: String?
    /// 这一页是否正显示着；在别的页面时回到前台不检测。
    @State private var visible = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    currentExit
                    ruleVerdict
                } header: {
                    Text("当前出口")
                } footer: {
                    Text("显示访问 \(ExitInspector.referenceHost) 时的出口；规则按访问 \(ExitInspector.referenceHosts.joined(separator: "、")) 时的出口逐个判定，与 Mac 版一致。"
                         + (model.checkedAt.map { "最近检测 \($0.formatted(date: .omitted, time: .standard))。" } ?? ""))
                }

                Section {
                    ForEach(model.domains, id: \.self) { domain in
                        DomainRow(domain: domain, result: model.results[domain],
                                  probing: model.probing || model.checking.contains(domain),
                                  current: model.currentObservation, target: settings.validTargetCountry,
                                  pinned: settings.validPinnedIP)
                    }
                    .onDelete { model.remove(at: $0) }
                    .onMove { model.move(from: $0, to: $1) }
                    if model.domains.isEmpty {
                        Text("还没有要检测的域名。点右上角的 + 添加。").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("分域名出口")
                } footer: {
                    Text("按当前网络（含 VPN 的分流规则）分别访问各域名的 /cdn-cgi/trace，显示该域名看到的出口 IP。只有接入 Cloudflare 的域名能回显 IP，其他域名只显示能否连接与延迟。")
                }

                if let notice {
                    Section { Text(notice).font(.footnote).foregroundStyle(.orange) }
                }
            }
            .navigationTitle("出口检测")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if model.probing {
                        ProgressView()
                    } else {
                        Button { Task { await model.probe() } } label: { Label("重新检测", systemImage: "arrow.clockwise") }
                    }
                    Button { adding = true } label: { Label("添加域名", systemImage: "plus") }
                }
            }
            .refreshable { await model.probe() }
            .sheet(isPresented: $adding) {
                AddDomainsSheet { notice = $0 }
            }
            .onChange(of: adding) { _, shown in
                // 每次打开添加页都清掉上一次的提示。
                if shown { notice = nil }
            }
        }
        // 打开这一页和回到前台时自动检测；刚检测过就不重复。
        .onAppear {
            visible = true
            Task { await model.probeIfStale() }
        }
        .onDisappear { visible = false }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, visible { Task { await model.probeIfStale(interrupted: true) } }
        }
    }

    /// 是否符合出口规则（目标地区、指定出口 IP）。没有设置规则或还没有结果时不显示。
    @ViewBuilder
    private var ruleVerdict: some View {
        if let error = settings.ruleError {
            // 规则写了一半或写错时不给结论，与 Mac 版一致：按残缺的规则显示「符合」会让人误以为出口没问题。
            Label("出口规则没有填对，无法判定是否符合：\(error)", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(.orange)
        } else if let verdict = model.verdict(country: settings.validTargetCountry, pinnedIP: settings.validPinnedIP) {
            // 结论只代表检测那一刻。页面一直开着时每隔一会儿重算一次过了多久，超过一分钟就不再用绿色或红色显示。
            TimelineView(.periodic(from: .now, by: 15)) { context in
                let age = model.checkedAt.map { context.date.timeIntervalSince($0) } ?? 0
                if age > 60 {
                    Label("\(Int(age / 60)) 分钟前检测时\(summary(verdict))。下拉重新检测。", systemImage: "clock")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    switch verdict {
                    case .pass:
                        Label("符合出口规则", systemImage: "checkmark.seal.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.green)
                    case .violation(let reason):
                        Label("不符合出口规则：\(reason)", systemImage: "xmark.octagon.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.red)
                    case .incomplete:
                        Label("有参考域名没测到，暂时无法确认是否符合出口规则。", systemImage: "questionmark.circle.fill")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func summary(_ verdict: ExitRule.Verdict) -> String {
        switch verdict {
        case .pass: return "符合出口规则"
        case .violation: return "不符合出口规则"
        case .incomplete: return "有参考域名没测到"
        }
    }

    /// 参考域名里走了别的出口、或没测到的，逐个列出。
    @ViewBuilder
    private var referenceNotes: some View {
        ForEach(model.divergentExits, id: \.host) { item in
            // 一个走 IPv4、一个走 IPv6 时，地址不同不代表出口不同。
            let mixed = model.currentObservation.map { $0.ip.contains(":") != item.observation.ip.contains(":") } ?? false
            Text(mixed
                 ? "\(item.host) 的出口是 \(item.observation.ip) · 地区 \(item.observation.country)（IPv4 / IPv6 不同，无法判断是不是同一个出口）"
                 : "\(item.host) 走另一个出口：\(item.observation.ip) · 地区 \(item.observation.country)")
                .font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
        }
        ForEach(model.unobservedReferences, id: \.self) { host in
            Text("\(host) 没测到").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var currentExit: some View {
        switch model.current?.outcome {
        case .observed(let observation):
            VStack(alignment: .leading, spacing: 6) {
                Text(observation.ip)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled).minimumScaleFactor(0.6).lineLimit(1)
                HStack(spacing: 8) {
                    Text("\(flag(observation.country)) 地区 \(observation.country)")
                    if let target = settings.validTargetCountry {
                        Badge(text: observation.country == target ? "符合目标 \(target)" : "目标是 \(target)",
                              color: observation.country == target ? .green : .red)
                    }
                    Spacer()
                    if let latency = model.current?.latency { LatencyText(latency: latency) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
                if let pinned = settings.validPinnedIP {
                    let same = IPAddress.normalized(observation.ip) == pinned
                    HStack(spacing: 8) {
                        Text("指定出口 \(pinned)").font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Badge(text: same ? "一致" : "不一致", color: same ? .green : .red)
                    }
                }
                referenceNotes
            }
            .padding(.vertical, 4)
        case .reachable, .unreachable, .invalidDomain:
            if model.observedReferences.isEmpty {
                if case .reachable = model.current?.outcome {
                    Label("出口服务没有返回有效的 IP 和地区。", systemImage: "questionmark.circle").foregroundStyle(.orange)
                } else {
                    Label("网络不通或检测超时。", systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                }
            } else {
                // 第一个参考域名没测到、别的测到了：照样列出来，不符合规则的原因就在这里。
                VStack(alignment: .leading, spacing: 6) {
                    Text("部分域名未测到").font(.headline)
                    ForEach(model.observedReferences, id: \.host) { item in
                        Text("\(item.host)：\(item.observation.ip) · \(flag(item.observation.country)) \(item.observation.country)")
                            .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    referenceNotes
                }
                .padding(.vertical, 4)
            }
        case nil:
            HStack(spacing: 10) {
                if model.probing { ProgressView() }
                Text(model.probing ? "正在检测…" : "尚未检测").foregroundStyle(.secondary)
            }
        }
    }
}

private struct DomainRow: View {
    let domain: String
    let result: DomainProbeResult?
    let probing: Bool
    let current: ExitObservation?
    let target: String?
    /// 已启用的指定出口 IP；有值时每个域名的出口与它比较，而不是与当前出口比较。
    let pinned: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(domain).font(.system(.subheadline, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let latency = result?.latency { LatencyText(latency: latency) }
            }
            switch result?.outcome {
            case .observed(let observation):
                HStack(spacing: 8) {
                    Text(observation.ip).font(.system(.footnote, design: .monospaced).weight(.medium))
                        .textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.7)
                    Text("\(flag(observation.country)) \(observation.country)").font(.footnote)
                        .foregroundStyle(target != nil && observation.country != target ? Color.red : Color.secondary)
                    if let pinned {
                        let same = IPAddress.normalized(observation.ip) == pinned
                        Badge(text: same ? "与指定出口一致" : "与指定出口不一致", color: same ? .green : .red)
                    } else if let current {
                        if current.ip.contains(":") != observation.ip.contains(":") {
                            // 一个走 IPv4、一个走 IPv6 时，地址不同不代表出口不同。
                            Badge(text: "IPv4 / IPv6 不同，无法比较", color: .gray)
                        } else {
                            let same = current.ip == observation.ip
                            Badge(text: same ? "与当前出口一致" : "与当前出口不同", color: same ? .green : .orange)
                        }
                    }
                }
            case .reachable:
                Text("可连接 · 未接入 Cloudflare，无法回显出口 IP").font(.footnote).foregroundStyle(.secondary)
            case .unreachable:
                Text("连接失败或超时").font(.footnote).foregroundStyle(.orange)
            case .invalidDomain:
                Text("域名格式无效").font(.footnote).foregroundStyle(.orange)
            case nil:
                Text(probing ? "检测中…" : "未检测").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct LatencyText: View {
    let latency: TimeInterval

    var body: some View {
        Text("\(Int((latency * 1000).rounded())) ms")
            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
            .lineLimit(1).fixedSize()
    }
}

/// 两位国家代码对应的旗帜符号。
func flag(_ country: String) -> String {
    let scalars = country.uppercased().unicodeScalars.compactMap { Unicode.Scalar(0x1F1E6 + $0.value - 65) }
    return scalars.count == 2 ? String(String.UnicodeScalarView(scalars)) : ""
}

private struct AddDomainsSheet: View {
    @EnvironmentObject private var model: ExitProbeModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var message: String?
    @FocusState private var focused: Bool
    /// 关闭后显示在列表下方的提示（例如「2 个已在列表中」）。
    let report: (String?) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 160)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($focused)
                } header: {
                    Text("域名")
                } footer: {
                    Text("每行一个，也可以用空格、逗号或分号分隔；可以直接粘贴网址，会自动取域名。")
                }
                if let message {
                    Section { Text(message).font(.footnote).foregroundStyle(.orange) }
                }
                Section {
                    Button("添加推荐域名") {
                        report(model.addRecommended())
                        dismiss()
                    }
                } footer: {
                    Text("补充 Claude 相关的常用域名，不会删除已有域名。")
                }
            }
            .navigationTitle("添加域名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        let result = model.add(text)
                        // 格式无效的条目留在输入框里方便修改；全部有效时关闭。
                        text = result.invalid.joined(separator: "\n")
                        message = result.message
                        if result.invalid.isEmpty {
                            report(result.message)
                            dismiss()
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }
}
