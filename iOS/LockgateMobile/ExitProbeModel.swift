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
    @Published private(set) var results: [String: DomainProbeResult] = [:]
    @Published private(set) var probing = false
    /// 刚添加、正在单独检测的域名。
    @Published private(set) var checking: Set<String> = []
    @Published private(set) var checkedAt: Date?
    /// 正在进行的一轮检测。由模型自己持有：页面切走或下拉手势取消时，检测照常做完，不会把被取消的请求记成「连接失败」。
    private var run: Task<Void, Never>?
    /// 每开始一轮检测加一；只有最新一轮的结果会被记录。
    private var generation = 0

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.domainsKey) ?? ProbeDomain.recommended
        var seen = Set<String>()
        domains = saved.compactMap(ProbeDomain.normalized).filter { seen.insert($0).inserted }
    }

    var currentObservation: ExitObservation? {
        if case .observed(let observation) = current?.outcome { return observation }
        return nil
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
        results = [:]
        let list = domains
        let task = Task {
            async let reference = ExitInspector.inspect(domain: ExitInspector.referenceHost, proxy: nil)
            async let finished: [String: DomainProbeResult] = ExitInspector.inspect(domains: list, proxy: nil) { domain, result in
                await self.record(domain, result, run: id)
            }
            let exit = await reference
            if generation == id { current = exit }
            _ = await finished
            guard generation == id else { return }
            checkedAt = Date()
            probing = false
            run = nil
        }
        run = task
        await task.value
    }

    /// 只记录最新一轮的结果；检测期间被移除的域名不再显示结果。
    private func record(_ domain: String, _ result: DomainProbeResult, run id: Int) {
        if generation == id, domains.contains(domain) { results[domain] = result }
    }

    /// 应用回到前台或页面重新显示时调用：距上次检测超过 `interval` 秒就重新检测。
    /// `interrupted` 表示离开过应用；这时正在进行的一轮会重新开始。
    func probeIfStale(after interval: TimeInterval = 30, interrupted: Bool = false) async {
        if probing {
            await probe(restart: interrupted)
        } else if let checkedAt, Date().timeIntervalSince(checkedAt) < interval {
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
