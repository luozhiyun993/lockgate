import CryptoKit
import Foundation

// 多设备用量同步：macOS 端把本机账本按天汇总后上传到用户自己的服务端，iOS 端读取各台机器的汇总。
// 两端共用这里的数据格式和请求；服务端实现与接口说明见 `server/` 和 `docs/usage-sync.md`。

/// 同步的一行用量：一台机器某一天里，同一 agent / 模型 / 项目 / 子代理的合计。
public struct SyncedUsageRow: Codable, Equatable, Sendable {
    /// `UsageAgent` 的原始值。用字符串保存，旧版客户端遇到新增的 agent 也能解码。
    public var agent: String
    public var model: String
    /// 项目目录名（不含完整路径）；上传方没有开启「上传项目目录名」时为空。
    public var project: String
    /// Claude Code 子代理类型；主会话为 nil。
    public var subagent: String?
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var cacheWriteLong: Int
    /// 上传方按自己的价格表估算的费用（美元）；价格未知时为 nil。
    public var cost: Double?

    public init(agent: String, model: String, project: String = "", subagent: String? = nil,
                counts: TokenCounts, cost: Double? = nil) {
        self.agent = agent
        self.model = model
        self.project = project
        self.subagent = subagent
        input = counts.input
        output = counts.output
        cacheRead = counts.cacheRead
        cacheWrite = counts.cacheWrite
        cacheWriteLong = counts.cacheWriteLong
        self.cost = cost
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        agent = try values.decode(String.self, forKey: .agent)
        model = try values.decode(String.self, forKey: .model)
        project = try values.decodeIfPresent(String.self, forKey: .project) ?? ""
        subagent = try values.decodeIfPresent(String.self, forKey: .subagent)
        input = try values.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try values.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try values.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try values.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
        cacheWriteLong = try values.decodeIfPresent(Int.self, forKey: .cacheWriteLong) ?? 0
        cost = try values.decodeIfPresent(Double.self, forKey: .cost)
    }

    public var counts: TokenCounts {
        TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite, cacheWriteLong: cacheWriteLong)
    }

    public var agentName: String { UsageAgent(rawValue: agent)?.displayName ?? agent }
}

/// 一台机器一天的全部行，加上内容哈希。哈希相同就不必重新上传。
public struct SyncedUsageDay: Codable, Equatable, Sendable {
    public var hash: String
    public var rows: [SyncedUsageRow]

    /// 行按固定顺序排列后计算哈希，保证同样的内容每次得到同样的结果。
    public init(rows: [SyncedUsageRow]) {
        self.rows = rows.sorted {
            ($0.agent, $0.model, $0.project, $0.subagent ?? "") < ($1.agent, $1.model, $1.project, $1.subagent ?? "")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self.rows)) ?? Data()
        hash = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// 同步用的日期写作 `2026-12-16`，取上传方本地时区的自然日，与那台机器上看到的「今天」一致。
///
/// 一律按公历书写，不跟随系统的日历设置：系统设成佛历、日本历、波斯历等时，年份和月份的写法不同，
/// 各台机器之间无法比较，服务端也可能拒收。
public enum UsageSyncDay {
    public static func calendar(timeZone: TimeZone = .current) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    public static func key(for date: Date, timeZone: TimeZone = .current) -> String {
        let parts = calendar(timeZone: timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func date(for key: String, timeZone: TimeZone = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, key.count == 10 else { return nil }
        return calendar(timeZone: timeZone).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// 今天往前数 `daysBack` 天的日期写法。
    public static func key(daysBack: Int, from now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let calendar = calendar(timeZone: timeZone)
        let today = calendar.startOfDay(for: now)
        return key(for: calendar.date(byAdding: .day, value: -daysBack, to: today) ?? today, timeZone: timeZone)
    }
}

extension UsageLedger {
    /// 把账本按天汇总成同步用的行。`includeProjects` 为 false 时不带项目目录名。
    /// `timeZone` 应当是统计这份账本时划分日期所用的时区；`home` 是用户目录，在它里面直接运行的会话记为 `~`，
    /// 不上传用户目录的名字（通常就是用户名）。
    public func syncDays(prices: PriceTable = PriceTable(), includeProjects: Bool,
                         timeZone: TimeZone = .current, home: String = NSHomeDirectory()) -> [String: SyncedUsageDay] {
        struct Group: Hashable {
            var day: String
            var agent: String
            var model: String
            var project: String
            var subagent: String?
        }
        var dayKeys: [Date: String] = [:]
        var groups: [Group: TokenCounts] = [:]
        for (key, counts) in buckets where counts.total > 0 {
            let day = dayKeys[key.day] ?? UsageSyncDay.key(for: key.day, timeZone: timeZone)
            dayKeys[key.day] = day
            var project = ""
            if includeProjects {
                let path = (key.project as NSString).standardizingPath
                project = path == (home as NSString).standardizingPath ? "~" : (path as NSString).lastPathComponent
            }
            // 服务端要求模型名不为空；日志里偶尔出现的空名字与解析不到模型时一样记为 unknown。
            let model = key.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "unknown" : key.model
            groups[Group(day: day, agent: key.agent.rawValue, model: model, project: project,
                         subagent: key.subagent), default: TokenCounts()] += counts
        }
        var rows: [String: [SyncedUsageRow]] = [:]
        for (group, counts) in groups {
            // 费用按汇总后的整数用量计算，不逐项累加浮点数：结果与遍历顺序无关，哈希才稳定。
            rows[group.day, default: []].append(SyncedUsageRow(
                agent: group.agent, model: group.model, project: group.project, subagent: group.subagent,
                counts: counts, cost: prices.cost(model: group.model, counts: counts)))
        }
        return rows.mapValues(SyncedUsageDay.init(rows:))
    }
}

/// 服务端记录的一台机器。
public struct SyncedDevice: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// 服务端最近一次收到这台机器上传的时间。
    public var updated: Date?
    public var days: [String: [SyncedUsageRow]]

    public init(id: String, name: String, updated: Date? = nil, days: [String: [SyncedUsageRow]] = [:]) {
        self.id = id
        self.name = name
        self.updated = updated
        self.days = days
    }
}

public struct SyncedUsageGroup: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// 这一项属于哪个 agent；按机器汇总的项和服务端传来的未知 agent 为 nil。
    public var agent: UsageAgent?
    public var counts = TokenCounts()
    /// 估算费用（美元），只含价格已知的部分。
    public var cost = 0.0
    /// 价格未知、未计入费用的 token 数。
    public var unpriced = 0
}

/// 某台机器某一天的合计，供趋势图使用。
public struct SyncedUsagePoint: Identifiable, Equatable, Sendable {
    public var day: String
    public var device: String
    public var tokens: Int
    public var cost: Double
    /// 价格未知、没有计入 `cost` 的 token 数。
    public var unpriced = 0
    public var id: String { "\(day)/\(device)" }
}

/// 某个 agent 某一天在所选机器上的合计，供趋势图和日历使用。
public struct SyncedUsageAgentDay: Identifiable, Equatable, Sendable {
    public var day: String
    public var agent: String
    public var tokens: Int
    public var cost: Double
    /// 价格未知、没有计入 `cost` 的 token 数。
    public var unpriced = 0
    public var id: String { "\(day)/\(agent)" }
}

public struct SyncedUsageSummary: Equatable, Sendable {
    public var total = TokenCounts()
    public var cost = 0.0
    public var unpriced = 0
    /// 所有机器都会列出，这段时间没有用量的显示为零。
    public var devices: [SyncedUsageGroup] = []
    public var agents: [SyncedUsageGroup] = []
    public var models: [SyncedUsageGroup] = []
    /// 同名项目跨机器合并，不同 agent 的分开列出。
    public var projects: [SyncedUsageGroup] = []
    /// Claude Code 主会话（标识为空）与各类子代理。
    public var subagents: [SyncedUsageGroup] = []
    public var points: [SyncedUsagePoint] = []
    public var days: [SyncedUsageAgentDay] = []

    public init() {}
}

/// 服务端返回的全部机器的用量。
public struct SyncedUsage: Codable, Equatable, Sendable {
    public var devices: [SyncedDevice]

    public init(devices: [SyncedDevice] = []) {
        self.devices = devices
    }

    /// 最早一条记录的日期。
    public var firstDay: String? { devices.flatMap { $0.days.keys }.min() }

    /// 只统计 `since` 当日及之后、`until` 当日及之前；`device` 不为 nil 时只看这一台机器。
    public func summary(since: String? = nil, until: String? = nil, device: String? = nil) -> SyncedUsageSummary {
        var summary = SyncedUsageSummary()
        var devices: [String: SyncedUsageGroup] = [:], agents: [String: SyncedUsageGroup] = [:]
        var models: [String: SyncedUsageGroup] = [:], projects: [String: SyncedUsageGroup] = [:]
        var subagents: [String: SyncedUsageGroup] = [:]
        var points: [String: SyncedUsagePoint] = [:], days: [String: SyncedUsageAgentDay] = [:]

        func add(_ groups: inout [String: SyncedUsageGroup], id: String, name: String, row: SyncedUsageRow,
                 agent: UsageAgent? = nil) {
            var group = groups[id] ?? SyncedUsageGroup(id: id, name: name, agent: agent)
            group.counts += row.counts
            if let cost = row.cost { group.cost += cost } else { group.unpriced += row.counts.total }
            groups[id] = group
        }

        for machine in self.devices where device == nil || device == machine.id {
            devices[machine.id] = SyncedUsageGroup(id: machine.id, name: machine.name)
            for (day, rows) in machine.days where day >= since ?? day && day <= until ?? day {
                var point = SyncedUsagePoint(day: day, device: machine.id, tokens: 0, cost: 0)
                for row in rows {
                    summary.total += row.counts
                    if let cost = row.cost { summary.cost += cost } else { summary.unpriced += row.counts.total }
                    add(&devices, id: machine.id, name: machine.name, row: row)
                    let agent = UsageAgent(rawValue: row.agent)
                    add(&agents, id: row.agent, name: row.agentName, row: row, agent: agent)
                    add(&models, id: "\(row.agent)/\(row.model)", name: row.model, row: row, agent: agent)
                    add(&projects, id: "\(row.agent)/\(row.project)", name: row.project, row: row, agent: agent)
                    if agent == .claudeCode {
                        add(&subagents, id: row.subagent ?? "", name: row.subagent ?? "", row: row, agent: agent)
                    }
                    point.tokens += row.counts.total
                    var total = days["\(day)/\(row.agent)"] ?? SyncedUsageAgentDay(day: day, agent: row.agent, tokens: 0, cost: 0)
                    total.tokens += row.counts.total
                    if let cost = row.cost {
                        point.cost += cost
                        total.cost += cost
                    } else {
                        point.unpriced += row.counts.total
                        total.unpriced += row.counts.total
                    }
                    days[total.id] = total
                }
                points[point.id] = point
            }
        }

        func sorted(_ groups: [String: SyncedUsageGroup]) -> [SyncedUsageGroup] {
            groups.values.sorted { ($0.counts.total, $1.id) > ($1.counts.total, $0.id) }
        }
        summary.devices = sorted(devices)
        summary.agents = sorted(agents)
        summary.models = sorted(models)
        summary.projects = sorted(projects)
        summary.subagents = sorted(subagents)
        summary.days = days.values.sorted { ($0.day, $0.agent) < ($1.day, $1.agent) }
        summary.points = points.values.sorted { ($0.day, $0.device) < ($1.day, $1.device) }
        return summary
    }
}

/// 用量服务端的地址与访问令牌。
public struct UsageSyncServer: Equatable, Sendable {
    public let baseURL: URL
    public let token: String

    /// 地址或令牌不可用时返回原因；可用时返回 nil。
    public static func validationError(address: String, token: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return "请填写服务器地址。" }
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else {
            return "服务器地址需要以 https:// 或 http:// 开头，例如 https://usage.example.com。"
        }
        if scheme == "http", !isLocal(host) {
            return "公网域名请使用 https://；http:// 只用于局域网或内网穿透的 IP 地址，否则令牌和用量会明文传输。"
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return "请填写访问令牌。" }
        guard token.utf8.allSatisfy({ (33...126).contains($0) }) else { return "访问令牌只能包含英文字母、数字和符号，不含空格。" }
        return nil
    }

    /// IP 地址、localhost、`.local` 和不带点的主机名：不经过公网域名解析，允许使用 http。
    static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if IPAddress.normalized(host) != nil || host == "localhost" || host.hasSuffix(".local") { return true }
        // 不带点的主机名必须像一个名字：纯数字或 0x 开头的写法会被系统当成 IP 地址的另一种写法（例如 134744072 就是 8.8.8.8）。
        return !host.contains(".") && host.contains(where: \.isLetter) && !host.hasPrefix("0x")
    }

    public init?(address: String, token: String) {
        guard Self.validationError(address: address, token: token) == nil else { return nil }
        var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        guard let url = URL(string: address) else { return nil }
        baseURL = url
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum UsageSyncError: Error, LocalizedError, Equatable {
    case unauthorized
    case rejected(status: Int, message: String)
    case invalidResponse
    case unreachable(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "访问令牌不正确。"
        case .rejected(let status, let message): return "服务端返回 \(status)\(message.isEmpty ? "" : "：\(message)")"
        case .invalidResponse: return "服务端的回应无法识别，请确认地址指向 Lockgate 用量服务端。"
        case .unreachable(let reason): return "无法连接服务端：\(reason)"
        }
    }
}

/// 服务端已有的某台机器的状态：名称和各天的内容哈希。
public struct RemoteDeviceState: Codable, Equatable, Sendable {
    public var name: String?
    public var days: [String: String]

    public init(name: String? = nil, days: [String: String] = [:]) {
        self.name = name
        self.days = days
    }
}

public struct UsageSyncClient: Sendable {
    /// 每次请求最多上传的天数，控制单个请求的大小。
    public static let daysPerUpload = 60

    public let server: UsageSyncServer
    private let session: URLSession

    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    public init(server: UsageSyncServer, session: URLSession? = nil) {
        self.server = server
        self.session = session ?? Self.defaultSession
    }

    /// 确认地址可达、令牌有效。
    public func ping() async throws {
        struct Reply: Decodable { var service: String }
        let reply = try JSONDecoder().decode(Reply.self, from: try await send("GET", "/v1/ping"), orThrow: .invalidResponse)
        guard reply.service == "lockgate-usage" else { throw UsageSyncError.invalidResponse }
    }

    public func deviceState(_ device: String) async throws -> RemoteDeviceState {
        try JSONDecoder().decode(RemoteDeviceState.self, from: try await send("GET", "/v1/devices/\(device)"),
                                 orThrow: .invalidResponse)
    }

    /// 上传并替换这些日期的内容，返回服务端现在为这台机器保存的天数。
    @discardableResult
    public func upload(device: String, name: String, days: [String: SyncedUsageDay]) async throws -> Int {
        struct Body: Encodable { var name: String; var days: [String: SyncedUsageDay] }
        struct Reply: Decodable { var stored: Int }
        let body = try JSONEncoder().encode(Body(name: name, days: days))
        return try JSONDecoder().decode(Reply.self, from: try await send("PUT", "/v1/devices/\(device)", body: body),
                                        orThrow: .invalidResponse).stored
    }

    /// 全部机器的用量；`since` 不为 nil 时只取这一天及之后的。
    public func usage(since: String? = nil) async throws -> SyncedUsage {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(SyncedUsage.self, from: try await send("GET", "/v1/usage", query: since.map { "since=\($0)" }),
                                  orThrow: .invalidResponse)
    }

    public func deleteDevice(_ device: String) async throws {
        _ = try await send("DELETE", "/v1/devices/\(device)")
    }

    /// 本机与服务端不一致、需要上传的日期。
    public static func pending(local: [String: SyncedUsageDay], remote: [String: String]) -> [String: SyncedUsageDay] {
        local.filter { remote[$0.key] != $0.value.hash }
    }

    /// 向服务端查询它已有的各天哈希，只上传缺少或不一致的日期，返回上传的天数。
    ///
    /// 每次都查询，不沿用上一次记下的状态：这样服务端不可用或令牌失效时能立刻发现，
    /// 服务端的记录被删除或清空后也会在下一次同步时补传全部日期。查询的回应只含日期和哈希，很小。
    /// 较新的日期先上传：某一批被服务端拒绝时，最近的用量已经传完。
    public func push(device: String, name: String, days: [String: SyncedUsageDay]) async throws -> Int {
        let state = try await deviceState(device)
        let pending = Self.pending(local: days, remote: state.days).sorted { $0.key > $1.key }
        guard !pending.isEmpty || state.name != name else { return 0 }
        var start = 0
        repeat {
            try Task.checkCancellation()
            // 没有要上传的日期时也发一次空请求，用来更新机器名称。
            let chunk = Dictionary(uniqueKeysWithValues: pending[start..<min(start + Self.daysPerUpload, pending.count)].map { ($0.key, $0.value) })
            _ = try await upload(device: device, name: name, days: chunk)
            start += Self.daysPerUpload
        } while start < pending.count
        return pending.count
    }

    private func send(_ method: String, _ path: String, query: String? = nil, body: Data? = nil) async throws -> Data {
        guard var parts = URLComponents(url: server.baseURL, resolvingAgainstBaseURL: false) else {
            throw UsageSyncError.invalidResponse
        }
        parts.path += path
        parts.query = query
        guard let url = parts.url else { throw UsageSyncError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UsageSyncError.unreachable(error.localizedDescription)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw UsageSyncError.invalidResponse }
        switch status {
        case 200..<300: return data
        case 401, 403: throw UsageSyncError.unauthorized
        default:
            struct Failure: Decodable { var error: String }
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? ""
            throw UsageSyncError.rejected(status: status, message: message)
        }
    }
}

private extension JSONDecoder {
    func decode<T: Decodable>(_ type: T.Type, from data: Data, orThrow failure: UsageSyncError) throws -> T {
        do { return try decode(type, from: data) } catch { throw failure }
    }
}

/// 用量数字的显示写法，macOS 与 iOS 共用。
public enum UsageFormat {
    /// 缩写的 token 数，例如 `1.2M`。
    public static func compact(_ tokens: Int) -> String {
        let value = Double(tokens)
        switch tokens {
        case 1_000_000_000...: return String(format: "%.2fB", value / 1e9)
        case 1_000_000...: return String(format: "%.1fM", value / 1e6)
        case 10_000...: return String(format: "%.0fK", value / 1e3)
        case 1_000...: return String(format: "%.1fK", value / 1e3)
        default: return "\(tokens)"
        }
    }

    public static func dollars(_ cost: Double) -> String {
        cost > 0 && cost < 0.01 ? "<$0.01" : String(format: "$%.2f", cost)
    }

    /// 带千位分隔的完整 token 数。
    public static func exact(_ tokens: Int) -> String { tokens.formatted(.number.grouping(.automatic)) }

    public static func breakdown(_ counts: TokenCounts) -> String {
        "输入 \(exact(counts.input)) · 输出 \(exact(counts.output)) · 缓存读取 \(exact(counts.cacheRead)) · 缓存写入 \(exact(counts.cacheWrite))"
    }

    public static func percent(_ part: Double, of whole: Double) -> String {
        whole > 0 ? String(format: "%.0f%%", part / whole * 100) : "0%"
    }
}
