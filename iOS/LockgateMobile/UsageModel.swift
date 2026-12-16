import Foundation
import LockgateCore

/// 从用量服务端读取各台 Mac 上传的用量。
@MainActor
final class UsageModel: ObservableObject {
    enum Range: String, CaseIterable {
        case today = "今天"
        case week = "近 7 天"
        case month = "近 30 天"
        case all = "全部"

        var days: Int? {
            switch self {
            case .today: return 1
            case .week: return 7
            case .month: return 30
            case .all: return nil
            }
        }
    }

    enum Metric: String, CaseIterable {
        case cost = "估算费用"
        case tokens = "Token"
    }

    /// 某一天所选机器的合计，以及其中各 agent 的部分。
    struct DayTotal: Equatable {
        var cost = 0.0
        var tokens = 0
        var unpriced = 0
        var agents: [UsageAgent: SyncedUsageAgentDay] = [:]
    }

    @Published var range: Range = .week { didSet { summarize() } }
    @Published var metric: Metric = .cost
    /// 只看这一台机器；nil 表示全部。
    @Published var device: String? { didSet { summarize() } }
    @Published private(set) var usage: SyncedUsage? { didSet { summarize() } }
    /// 当前时间范围和所选机器的汇总。数据或筛选条件变化时才重算，界面重绘不重算。
    @Published private(set) var summary = SyncedUsageSummary()
    /// 所选机器全部历史的逐日用量，供趋势图和日历使用，不随时间范围变化。日期按手机的时区落在当天零点。
    @Published private(set) var daily: [Date: DayTotal] = [:]
    @Published private(set) var loading = false
    @Published private(set) var failure: String?
    @Published private(set) var updated: Date?
    private var loadedFrom: UsageSyncServer?
    /// 正在进行的读取。由模型自己持有：发起它的页面切走时读取照常完成，不会把「已取消」当成读取失败显示出来。
    private var fetch: (server: UsageSyncServer, task: Task<Void, Never>)?
    /// 每开始一次读取加一；只有最新一次的结果会被采用。
    private var request = 0

    var devices: [SyncedDevice] { usage?.devices ?? [] }

    /// 读取用量，返回时读取已经结束。同一个服务端已有读取在进行时等它结束；换了服务端时放弃旧的读取。
    func refresh(server: UsageSyncServer?) async {
        guard let server else {
            abandonFetch()
            usage = nil
            failure = nil
            updated = nil
            loadedFrom = nil
            device = nil
            return
        }
        if let fetch, fetch.server == server {
            await fetch.task.value
            return
        }
        abandonFetch()
        if loadedFrom != server {
            // 换了服务端：不再显示上一个服务端的数据。
            usage = nil
            updated = nil
            device = nil
            failure = nil
        }
        loadedFrom = server
        loading = true
        let id = request
        let task = Task {
            let result: Result<SyncedUsage, Error>
            do {
                result = .success(try await UsageSyncClient(server: server).usage())
            } catch {
                result = .failure(error)
            }
            guard request == id else { return }
            fetch = nil
            loading = false
            switch result {
            case .success(let fetched):
                usage = fetched
                updated = Date()
                failure = nil
                if let device, !fetched.devices.contains(where: { $0.id == device }) { self.device = nil }
            case .failure(let error):
                failure = error.localizedDescription
            }
        }
        fetch = (server, task)
        await task.value
    }

    /// 放弃正在进行的读取：它的结果不再采用。
    private func abandonFetch() {
        request += 1
        fetch?.task.cancel()
        fetch = nil
        loading = false
    }

    /// 从服务端删除一台机器的记录。失败时返回原因。
    func delete(_ target: SyncedDevice, server: UsageSyncServer) async -> String? {
        do {
            try await UsageSyncClient(server: server).deleteDevice(target.id)
        } catch {
            return error.localizedDescription
        }
        usage?.devices.removeAll { $0.id == target.id }
        if device == target.id { device = nil }
        if fetch != nil {
            // 删除前发出的读取可能还带着这台机器，放弃它重新读取。
            abandonFetch()
            await refresh(server: server)
        }
        return nil
    }

    /// 当前时间范围的起始日期（按手机的本地时区）；「全部」时为 nil。
    var since: String? { range.days.map { UsageSyncDay.key(daysBack: $0 - 1) } }

    /// 有记录的第一天和最后一天。
    var recordedDays: ClosedRange<Date>? {
        guard let first = daily.keys.min(), let last = daily.keys.max() else { return nil }
        return first...last
    }

    /// 某一天所选机器的汇总，供当日详情使用。
    func detail(for date: Date) -> SyncedUsageSummary {
        let day = UsageSyncDay.key(for: date)
        return usage?.summary(since: day, until: day, device: device) ?? SyncedUsageSummary()
    }

    private func summarize() {
        guard let usage else {
            summary = SyncedUsageSummary()
            daily = [:]
            return
        }
        summary = usage.summary(since: since, device: device)
        var daily: [Date: DayTotal] = [:]
        // 时间范围是「全部」时上面的汇总已经覆盖全部历史，不用再算一遍。
        for day in since == nil ? summary.days : usage.summary(device: device).days {
            guard let date = UsageSyncDay.date(for: day.day) else { continue }
            var total = daily[date] ?? DayTotal()
            total.cost += day.cost
            total.tokens += day.tokens
            total.unpriced += day.unpriced
            if let agent = UsageAgent(rawValue: day.agent) { total.agents[agent] = day }
            daily[date] = total
        }
        self.daily = daily
    }
}
