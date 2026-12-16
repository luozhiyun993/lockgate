#if os(macOS)
import Foundation
import Darwin

public struct LockgateSettings: Codable, Equatable {
    public var country = "JP"
    public var pinnedIP = ""
    public var pinEnabled = false
    public var protectDesktop = true
    public var protectCLI = true
    public var desktopApplicationPath = ""
    public var cliExecutablePath = ""
    /// 急停时一并终止的自定义软件：`.app` 应用包路径或单个可执行文件路径。
    public var customStopApplications: [String] = []
    public var networkFilter: NetworkFilterPreferences?

    public var filterPreferences: NetworkFilterPreferences {
        get { networkFilter ?? NetworkFilterPreferences() }
        set { networkFilter = newValue }
    }

    public init() {}

    enum CodingKeys: String, CodingKey {
        case country, pinnedIP, pinEnabled, protectDesktop, protectCLI, desktopApplicationPath, cliExecutablePath, customStopApplications, networkFilter
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        country = try values.decode(String.self, forKey: .country)
        pinnedIP = try values.decode(String.self, forKey: .pinnedIP)
        pinEnabled = try values.decode(Bool.self, forKey: .pinEnabled)
        protectDesktop = try values.decode(Bool.self, forKey: .protectDesktop)
        protectCLI = try values.decode(Bool.self, forKey: .protectCLI)
        desktopApplicationPath = try values.decodeIfPresent(String.self, forKey: .desktopApplicationPath) ?? ""
        cliExecutablePath = try values.decodeIfPresent(String.self, forKey: .cliExecutablePath) ?? ""
        customStopApplications = try values.decodeIfPresent([String].self, forKey: .customStopApplications) ?? []
        networkFilter = try values.decodeIfPresent(NetworkFilterPreferences.self, forKey: .networkFilter)
    }

    public var validationError: String? {
        if let error = filterPreferences.validationError { return error }
        if country.count != 2 || !country.utf8.allSatisfy({ (65...90).contains($0) }) {
            return "目标地区需要填写两位大写国家代码，例如 JP。"
        }
        if pinEnabled && IPAddress.normalized(pinnedIP) == nil {
            return "请输入有效的公网 IPv4 或 IPv6 地址，不包含端口。"
        }
        if pinEnabled && !IPAddress.isPublic(pinnedIP) {
            return "指定出口应为公网地址，不能使用本机、局域网或 Fake-IP 地址。"
        }
        if !protectDesktop && !protectCLI { return "至少选择一个保护对象。" }
        for path in [desktopApplicationPath, cliExecutablePath] where !path.isEmpty {
            if !(path.hasPrefix("/") || path.hasPrefix("~/")) || path.contains("\0") || path.contains("\n") {
                return "安装路径请填写绝对路径或以 ~/ 开头的路径。"
            }
        }
        return CustomStopTargets.validationError(customStopApplications)
    }
}

public enum LocalHealth: Equatable {
    case healthy(interface: String)
    case unsafe(String)
    case unknown(String)

    public var summary: String {
        switch self {
        case .healthy(let interface): return "网络路径已确认 · \(interface)"
        case .unsafe(let reason), .unknown(let reason): return reason
        }
    }
}

public enum ProcessHealth: Equatable {
    case healthy(count: Int)
    case partial(count: Int, reason: String)
    case unknown(String)

    public init(targets: [ProcessIdentity]?) {
        if let targets {
            self = .healthy(count: targets.count)
        } else {
            self = .unknown("无法读取受保护进程，启动门禁保持关闭。")
        }
    }

    public var count: Int? {
        switch self {
        case .healthy(let count), .partial(let count, _): return count
        case .unknown: return nil
        }
    }

    public var blockingReason: String? {
        switch self {
        case .healthy: return nil
        case .partial(_, let reason), .unknown(let reason): return reason
        }
    }

    public var summary: String {
        switch self {
        case .healthy(let count): return "进程检查已完成 · 已识别 \(count) 个受保护进程"
        case .partial(let count, let reason): return "已识别 \(count) 个受保护进程 · \(reason)"
        case .unknown(let reason): return reason
        }
    }
}

public enum ExitHealth: Equatable, Sendable {
    case known(ExitObservation)
    case unknown(String)
}

/// 访问某个参考域名时测到的出口。
public struct ExitCheck: Equatable, Sendable {
    public let host: String
    public let health: ExitHealth

    public init(host: String, health: ExitHealth) {
        self.host = host
        self.health = health
    }
}

/// 一轮出口检测的结果：`ExitInspector.referenceHosts` 里的每个域名各测一次。
/// 代理的分流规则可能让不同域名走不同节点，所以规则要求每个域名的出口都符合，而不是只看其中一个。
public struct ExitStatus: Equatable, Sendable {
    public var checks: [ExitCheck]

    public init(checks: [ExitCheck]) {
        self.checks = checks
    }

    /// 还没有可用的检测结果。
    public static func unknown(_ reason: String) -> ExitStatus {
        ExitStatus(checks: [ExitCheck(host: "", health: .unknown(reason))])
    }

    /// 各参考域名里实际测到的出口，按参考域名的顺序。
    public var observed: [(host: String, observation: ExitObservation)] {
        checks.compactMap { check in
            if case .known(let observation) = check.health { return (check.host, observation) }
            return nil
        }
    }

    /// 界面和「出口 IP 是否变化」使用的出口：全部参考域名都测到时取第一个，否则为未确认及其原因。
    public var summary: ExitHealth {
        for check in checks {
            if case .unknown = check.health { return check.health }
        }
        return checks.first?.health ?? .unknown("等待出口检测。")
    }
}

public enum Decision: Equatable {
    case allow
    case warn(String)
    case trip(String)
    case wait(String)

    public var mayLaunch: Bool {
        switch self {
        case .allow, .warn: return true
        case .trip, .wait: return false
        }
    }
}

public enum LockgatePolicy {
    /// 只有一个出口结果时的写法，等价于只含这一个结果的 `ExitStatus`。
    public static func evaluate(settings: LockgateSettings, local: LocalHealth,
                                exit: ExitHealth, processes: ProcessHealth? = nil, previousIP: String? = nil,
                                now: Date = Date()) -> Decision {
        evaluate(settings: settings, local: local, exits: ExitStatus(checks: [ExitCheck(host: "", health: exit)]),
                 processes: processes, previousIP: previousIP, now: now)
    }

    /// 测到的每个出口都必须符合规则：任何一个参考域名的出口地区或指定 IP 不符就急停，即使别的域名没测到。
    /// 没测到的域名只让门禁等待，不急停。
    public static func evaluate(settings: LockgateSettings, local: LocalHealth,
                                exits: ExitStatus, processes: ProcessHealth? = nil, previousIP: String? = nil,
                                now: Date = Date()) -> Decision {
        if let error = settings.validationError { return .wait(error) }
        if case .unsafe(let reason) = local { return .trip(reason) }
        let observed = exits.observed
        // 所有域名都测到、而且走同一个出口时，原因沿用原来的写法；出口不同或有域名没测到时写明是哪个域名，
        // 方便对照代理的分流规则，也不会把「这个域名不符」读成「整体出口不符」。
        let uniform = observed.count == exits.checks.count && Set(observed.map(\.observation.ip)).count <= 1
        for (host, observation) in observed {
            guard now.timeIntervalSince(observation.timestamp) >= -5,
                  now.timeIntervalSince(observation.timestamp) <= 25 else {
                return .wait("出口信息已过期，等待重新检测。")
            }
            let subject = uniform || host.isEmpty ? "出口" : "访问 \(host) 的出口"
            if settings.pinEnabled,
               IPAddress.normalized(settings.pinnedIP) != IPAddress.normalized(observation.ip) {
                return .trip("\(subject) IP 与手动指定的地址不一致。")
            }
            if observation.country != settings.country {
                return .trip("\(subject)地区为 \(observation.country)，目标地区为 \(settings.country)。")
            }
        }
        if case .unknown(let reason) = local { return .wait(reason) }
        if let reason = processes?.blockingReason { return .wait(reason) }
        guard case .known(let observation) = exits.summary else {
            if case .unknown(let reason) = exits.summary { return .wait(reason) }
            return .wait("等待出口检测。")
        }
        if let previousIP, previousIP != observation.ip {
            return .warn("出口 IP 已变化，地区仍符合要求。")
        }
        return .allow
    }
}

public struct ProtectionState: Codable {
    public var settings = LockgateSettings()
    public var enabled = false
    public var lockedReason: String?
    public var heartbeat = Date.distantPast
    public var lastIP: String?
    public var filterReadyUntil: Date?

    public init() {}

    public mutating func observe(_ decision: Decision) {
        guard enabled, lockedReason == nil else { return }
        if case .trip(let reason) = decision { lockedReason = reason }
    }

    public mutating func recover(_ decision: Decision) -> Bool {
        guard enabled, decision.mayLaunch else { return false }
        lockedReason = nil
        return true
    }

    public func permitsLaunch(_ decision: Decision, now: Date = Date()) -> Bool {
        enabled && lockedReason == nil && decision.mayLaunch
            && now.timeIntervalSince(heartbeat) >= -5 && now.timeIntervalSince(heartbeat) < 8
            && (!settings.filterPreferences.enabled || (filterReadyUntil.map { $0 > now && $0.timeIntervalSince(now) <= 5 } ?? false))
    }
}

public struct StateStore {
    public let directory: URL
    public var url: URL { directory.appendingPathComponent("state.json") }

    /// 默认状态目录。首次使用时，如果只存在改名前的 `AgentAccountGuardian` 目录，
    /// 会把它复制过来，保证已有设置和锁定不会因为改名而丢失。
    public static let defaultDirectory: URL = {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        let directory = support.appendingPathComponent("Lockgate")
        migrateLegacyDirectory(from: support.appendingPathComponent("AgentAccountGuardian"), to: directory)
        return directory
    }()

    public init(directory: URL = StateStore.defaultDirectory) {
        self.directory = directory
    }

    /// 仅在新目录不存在时复制；保留旧目录，仍在运行的旧版本不受影响。
    public static func migrateLegacyDirectory(from legacy: URL, to directory: URL) {
        let files = FileManager.default
        guard !files.fileExists(atPath: directory.path), files.fileExists(atPath: legacy.path) else { return }
        try? files.copyItem(at: legacy, to: directory)
    }

    public func load() throws -> ProtectionState {
        guard FileManager.default.fileExists(atPath: url.path) else { return ProtectionState() }
        return try JSONDecoder().decode(ProtectionState.self, from: Data(contentsOf: url))
    }

    public func save(_ state: ProtectionState) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
#endif
