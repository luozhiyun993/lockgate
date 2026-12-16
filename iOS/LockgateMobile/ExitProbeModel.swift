import LockgateCore
import SwiftUI

/// 出口检测：按系统当前的网络设置（含 VPN）访问各域名的 Cloudflare trace，读取对方看到的出口 IP。
/// 所有请求都不指定代理（`proxy: nil`）：iOS 上应用读不到也不该绕过系统的网络设置。
@MainActor
final class ExitProbeModel: ObservableObject {
    private static let domainsKey = "probeDomains"

    @Published private(set) var domains: [String]
    /// 当前出口：访问 `ExitInspector.referenceHost` 时的出口。
    @Published private(set) var current: DomainProbeResult?
    /// 各参考域名（`ExitInspector.referenceHosts`）这一轮的结果；出口规则按它们逐个判定，与 Mac 版一致。一轮没做完时为空。
    @Published private(set) var references: [String: DomainProbeResult] = [:]
    @Published private(set) var results: [String: DomainProbeResult] = [:]
    @Published private(set) var probing = false
    /// 刚添加、正在单独检测的域名。
    @Published private(set) var checking: Set<String> = []
    @Published private(set) var checkedAt: Date?
    /// 正在进行的一轮检测。由模型自己持有：页面切走或下拉手势取消时，检测照常做完，不会把被取消的请求记成「连接失败」。
    private var run: Task<Void, Never>?
    /// 每开始一轮检测加一；只有最新一轮的结果会被记录。
    private var generation = 0
    /// 这一轮里已经有结果的参考域名；全部到齐后才交给 `references`，规则不按半轮结果判定。
    private var arrived: [String: DomainProbeResult] = [:]

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.domainsKey) ?? ProbeDomain.recommended
        var seen = Set<String>()
        domains = saved.compactMap(ProbeDomain.normalized).filter { seen.insert($0).inserted }
    }

    var currentObservation: ExitObservation? {
        if case .observed(let observation) = current?.outcome { return observation }
        return nil
    }

    /// 已经测到出口的参考域名，按 `referenceHosts` 的顺序。
    var observedReferences: [(host: String, observation: ExitObservation)] {
        ExitInspector.referenceHosts.compactMap { host in
            if case .observed(let observation) = references[host]?.outcome { return (host, observation) }
            return nil
        }
    }

    /// 这一轮没测到出口的参考域名。
    var unobservedReferences: [String] {
        guard !references.isEmpty else { return [] }
        let observed = Set(observedReferences.map(\.host))
        return ExitInspector.referenceHosts.filter { !observed.contains($0) }
    }

    /// 只测一遍各参考域名，不改动页面上的结果。「使用当前出口」用它拿一份此刻的出口。
    func freshReferenceExits() async -> [(host: String, observation: ExitObservation)] {
        let exits = await ExitInspector.inspect(domains: ExitInspector.referenceHosts, proxy: nil)
        return ExitInspector.referenceHosts.compactMap { host in
            if case .observed(let observation) = exits[host]?.outcome { return (host, observation) }
            return nil
        }
    }

    /// 走的出口与当前出口不同的参考域名。
    var divergentExits: [(host: String, observation: ExitObservation)] {
        guard let current = currentObservation else { return [] }
        return observedReferences.filter { $0.observation.ip != current.ip }
    }

    /// 按出口规则判定这一轮的结果；还没有结果，或没有设置任何规则时为 nil。
    func verdict(country: String?, pinnedIP: String?) -> ExitRule.Verdict? {
        guard references.count == ExitInspector.referenceHosts.count, country != nil || pinnedIP != nil else { return nil }
        return ExitRule.verdict(hosts: ExitInspector.referenceHosts, observed: observedReferences,
                                country: country, pinnedIP: pinnedIP)
    }

    /// 检测全部域名，返回时这一轮已经结束。
    ///
    /// 已有一轮在进行时默认等它结束；`restart` 为 true 时放弃那一轮重新开始
    /// （例如中途离开过应用，网络可能已经变了，那一轮的结果一半新一半旧）。
    func probe(restart: Bool = false) async {
        if let run, !restart {
            await run.value
            return
        }
        run?.cancel()
        generation += 1
        let id = generation
        probing = true
        current = nil
        references = [:]
        arrived = [:]
        results = [:]
        // 参考域名排在最前、每个域名一轮只测一次：列表里同名的那一行用的就是判定规则的那次结果，两处不会对不上。
        let hosts = ExitInspector.referenceHosts
        let list = hosts + domains.filter { !hosts.contains($0) }
        let task = Task {
            _ = await ExitInspector.inspect(domains: list, proxy: nil) { domain, result in
                self.record(domain, result, run: id)
            }
            guard generation == id else { return }
            checkedAt = Date()
            probing = false
            run = nil
        }
        run = task
        await task.value
    }

    /// 只记录最新一轮的结果；检测期间被移除的域名不再显示结果。
    /// 当前出口一测到就显示；规则要等参考域名全部有结果后才判定。
    private func record(_ domain: String, _ result: DomainProbeResult, run id: Int) {
        guard generation == id else { return }
        if domains.contains(domain) { results[domain] = result }
        guard ExitInspector.referenceHosts.contains(domain) else { return }
        if domain == ExitInspector.referenceHost { current = result }
        arrived[domain] = result
        if arrived.count == ExitInspector.referenceHosts.count { references = arrived }
    }

    /// 应用回到前台或页面重新显示时调用：距上次检测超过 `interval` 秒就重新检测。
    /// `interrupted` 表示离开过应用：期间可能切换过 VPN 节点，所以不管隔了多久都重新检测，正在进行的一轮也重新开始。
    func probeIfStale(after interval: TimeInterval = 30, interrupted: Bool = false) async {
        if probing {
            await probe(restart: interrupted)
        } else if !interrupted, let checkedAt, Date().timeIntervalSince(checkedAt) < interval {
            return
        } else {
            await probe()
        }
    }

    /// 添加一个或多个域名。返回无法识别的条目和提示；全部添加成功时提示为 nil。
    func add(_ text: String) -> (invalid: [String], message: String?) {
        let result = ProbeDomain.merge(text, into: domains)
        if !result.added.isEmpty {
            domains.append(contentsOf: result.added)
            save()
            let added = result.added
            // 新加的域名立即检测一次，不重测其他域名。正在进行的一轮不包含它们；
            // 期间如果开始了新的一轮，新一轮会覆盖它们，这里的结果就不再记录。
            let id = generation
            checking.formUnion(added)
            Task {
                let fresh = await ExitInspector.inspect(domains: added, proxy: nil)
                for (domain, outcome) in fresh { record(domain, outcome, run: id) }
                checking.subtract(added)
            }
        }
        return (result.invalid, result.message)
    }

    func addRecommended() -> String? {
        add(ProbeDomain.recommended.joined(separator: "\n")).message
    }

    func remove(at offsets: IndexSet) {
        for index in offsets {
            results[domains[index]] = nil
            checking.remove(domains[index])
        }
        domains.remove(atOffsets: offsets)
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        domains.move(fromOffsets: source, toOffset: destination)
        save()
    }

    private func save() {
        UserDefaults.standard.set(domains, forKey: Self.domainsKey)
    }
}
