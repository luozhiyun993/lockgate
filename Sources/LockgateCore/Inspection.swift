import Foundation
import Darwin

public struct CommandResult {
    public let status: Int32
    public let output: String
}

public enum Command {
    public static func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        // 输出要按固定格式解析：强制 C 区域设置，避免命令输出随系统语言或地区改变格式。
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        do {
            try process.run()
            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()
            return CommandResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        } catch {
            return CommandResult(status: -1, output: "")
        }
    }
}

public struct ProcessIdentity: Equatable {
    public let pid: Int32
    public let uid: UInt32
    /// 进程启动时刻的不透明标识，只用于判断「还是不是同一个进程」。
    /// 取自内核记录的启动时间（Unix 秒.微秒），与系统语言、地区和时区无关。
    public let started: String
    public let executable: String
    public let executableVerified: Bool

    public init(pid: Int32, uid: UInt32, started: String, executable: String, executableVerified: Bool = true) {
        self.pid = pid
        self.uid = uid
        self.started = started
        self.executable = executable
        self.executableVerified = executableVerified
    }

    func resolvingExecutable(_ path: String?) -> ProcessIdentity {
        guard let path, path.hasPrefix("/") else { return self }
        return ProcessIdentity(pid: pid, uid: uid, started: started, executable: path)
    }
}

public struct ProcessInspection {
    public let targets: [ProcessIdentity]
    public let failureReason: String?

    public init(targets: [ProcessIdentity], failureReason: String? = nil) {
        self.targets = targets
        self.failureReason = failureReason
    }

    public var health: ProcessHealth {
        guard let failureReason else { return .healthy(count: targets.count) }
        return targets.isEmpty ? .unknown(failureReason) : .partial(count: targets.count, reason: failureReason)
    }
}

public enum ProcessInspector {
    /// 直接向内核查询进程列表，不解析 `ps` 的文本输出：`ps` 的启动时间格式随系统语言和地区变化，
    /// 时区改变时同一进程的显示也会变。读不到信息的进程（其他用户的进程、刚退出的进程）直接跳过。
    public static func snapshot() -> [ProcessIdentity]? {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 1 else { return nil }
            return identity(pid: pid)
        }
    }

    static func identity(pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size else { return nil }
        let started = startIdentity(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        if pid != getpid(), info.pbi_uid == getuid(), let path = executablePath(pid: pid) {
            return ProcessIdentity(pid: pid, uid: info.pbi_uid, started: started, executable: path)
        }
        // 取不到可执行路径时只留下进程名，标记为未核实：可以提示，但不能据此终止。
        let longName = withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let shortName = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let name = longName.isEmpty ? shortName : longName
        guard !name.isEmpty else { return nil }
        return ProcessIdentity(pid: pid, uid: info.pbi_uid, started: started, executable: name, executableVerified: false)
    }

    static func startIdentity(seconds: UInt64, microseconds: UInt64) -> String {
        "\(seconds).\(String(microseconds).leftPadded(to: 6))"
    }

    public static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBytes { bytes in
            proc_pidpath(pid, bytes.baseAddress, UInt32(bytes.count))
        }
        guard count > 0 else { return kernelExecutablePath(pid: pid) }
        let path = String(cString: buffer)
        return path.hasPrefix("/") ? path : kernelExecutablePath(pid: pid)
    }

    private static func kernelArgumentsData(pid: Int32) -> Data? {
        var request = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&request, u_int(request.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size < 2_097_152 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, u_int(request.count), &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= buffer.count else { return nil }
        return Data(buffer.prefix(size))
    }

    static func executablePath(fromKernelArguments data: Data) -> String? {
        let bytes = [UInt8](data)
        let start = MemoryLayout<Int32>.size
        guard bytes.count > start,
              let end = bytes[start...].firstIndex(of: 0), end > start,
              let path = String(bytes: bytes[start..<end], encoding: .utf8), path.hasPrefix("/") else { return nil }
        return path
    }

    private static func kernelExecutablePath(pid: Int32) -> String? {
        // KERN_PROCARGS2 starts with the kernel's executable path, before argv/env.
        // Use only that path as fallback; never use mutable argv[0] to verify identity.
        guard let data = kernelArgumentsData(pid: pid) else { return nil }
        return executablePath(fromKernelArguments: data)
    }

    private static func desktopPath(_ path: String) -> Bool {
        InstallationDiscovery.desktopApplication(containingExecutable: path) != nil
    }

    /// 可执行文件名（小写）。只做字符串处理：`URL(fileURLWithPath:)` 会为判断是否目录而访问文件系统，
    /// 巡检要对每个进程取一次名字。
    static func executableName(_ path: String) -> String {
        (path as NSString).lastPathComponent.lowercased()
    }

    static func hasUnresolvedCandidate(_ identity: ProcessIdentity, settings: LockgateSettings,
                                       uid: UInt32 = getuid(), cliExecutable: String? = nil,
                                       arguments: [String] = [], installations: ClaudeInstallations? = nil,
                                       workingDirectory: String? = nil,
                                       canonical: (String) -> String = InstallationDiscovery.canonical) -> Bool {
        guard identity.uid == uid, identity.pid != getpid(), !identity.executableVerified else { return false }
        let name = executableName(identity.executable)
        let desktop = installations?.containsDesktopExecutable(identity.executable, canonical: canonical)
            ?? desktopPath(identity.executable)
        if settings.protectDesktop, desktop || name == "claude" { return true }
        guard settings.protectCLI else { return false }
        if name == "claude" || identity.executable == cliExecutable { return true }
        if let installations, installations.nativeExecutables.contains(canonical(identity.executable)) { return true }
        return ["node", "bun"].contains(name) && isCLIEntrypoint(arguments, cliExecutable: cliExecutable,
            installations: installations, workingDirectory: workingDirectory)
    }

    static func isCLIEntrypoint(_ arguments: [String], cliExecutable: String?,
                               installations: ClaudeInstallations? = nil, workingDirectory: String? = nil) -> Bool {
        guard let entry = InstallationDiscovery.scriptArgument(arguments, workingDirectory: workingDirectory) else { return false }
        if let installations, installations.scriptEntrypoints.contains(entry) { return true }
        if let cliExecutable, entry == InstallationDiscovery.canonical(cliExecutable) { return true }
        // The manifest declares the package identity and CLI bin entry, independent of installation location/name.
        return InstallationDiscovery.packageEntrypoint(containing: entry) == entry
    }

    public static func arguments(pid: Int32) -> [String] {
        guard let data = kernelArgumentsData(pid: pid) else { return [] }
        let buffer = [UInt8](data)
        let size = buffer.count
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count < 8192 else { return [] }
        var position = MemoryLayout<Int32>.size
        while position < size && buffer[position] != 0 { position += 1 }
        while position < size && buffer[position] == 0 { position += 1 }
        var arguments: [String] = []
        for _ in 0..<count {
            let start = position
            while position < size && buffer[position] != 0 { position += 1 }
            guard position < size else { return [] }
            arguments.append(String(decoding: buffer[start..<position], as: UTF8.self))
            position += 1
        }
        return arguments
    }

    public static func claudeCommand(settings: LockgateSettings = LockgateSettings()) -> URL? {
        InstallationDiscovery.discover(settings: settings).cliCommands.first
    }

    public static func workingDirectory(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = MemoryLayout<proc_vnodepathinfo>.size
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(size)) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.hasPrefix("/") ? path : nil
    }

    public static func isProtected(_ identity: ProcessIdentity, settings: LockgateSettings,
                                   uid: UInt32 = getuid(), cliExecutable: String? = nil,
                                   arguments: [String] = [], installations: ClaudeInstallations? = nil,
                                   workingDirectory: String? = nil,
                                   canonical: (String) -> String = InstallationDiscovery.canonical) -> Bool {
        guard identity.uid == uid, identity.pid != getpid(), identity.executableVerified else { return false }
        let desktop = installations?.containsDesktopExecutable(identity.executable, canonical: canonical)
            ?? desktopPath(identity.executable)
        if settings.protectDesktop, desktop { return true }
        guard settings.protectCLI else { return false }
        if identity.executable == cliExecutable { return true }
        if let installations, installations.nativeExecutables.contains(canonical(identity.executable)) { return true }
        let name = executableName(identity.executable)
        return ["node", "bun"].contains(name) && isCLIEntrypoint(arguments, cliExecutable: cliExecutable,
            installations: installations, workingDirectory: workingDirectory)
    }

    enum ProcessLifecycle {
        case running, gone, unknown
    }

    static func lifecycle(pid: Int32) -> ProcessLifecycle {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        errno = 0
        let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        if count == size { return info.pbi_status == UInt32(SZOMB) ? .gone : .running }
        return errno == ESRCH ? .gone : .unknown
    }

    static func evaluate(_ processes: [ProcessIdentity], settings: LockgateSettings,
                         uid: UInt32 = getuid(), cliExecutable: String? = nil,
                         installations: ClaudeInstallations? = nil,
                         arguments: (Int32) -> [String], lifecycle: (Int32) -> ProcessLifecycle,
                         workingDirectory: (Int32) -> String? = { _ in nil },
                         canonical: (String) -> String = InstallationDiscovery.canonical) -> ProcessInspection {
        var targets: [ProcessIdentity] = []
        var unresolved = 0
        for identity in processes where identity.uid == uid && identity.pid != getpid() {
            let name = executableName(identity.executable)
            let entryArguments = settings.protectCLI && ["node", "bun"].contains(name) ? arguments(identity.pid) : []
            let directory = entryArguments.count > 1 ? workingDirectory(identity.pid) : nil
            if isProtected(identity, settings: settings, uid: uid, cliExecutable: cliExecutable,
                           arguments: entryArguments, installations: installations, workingDirectory: directory,
                           canonical: canonical) {
                targets.append(identity)
            } else if hasUnresolvedCandidate(identity, settings: settings, uid: uid,
                                             cliExecutable: cliExecutable, arguments: entryArguments,
                                             installations: installations, workingDirectory: directory,
                                             canonical: canonical) {
                // A process that has exited cannot send traffic and must not keep the gate closed.
                if case .gone = lifecycle(identity.pid) { continue }
                unresolved += 1
            }
        }
        let reason = unresolved == 0 ? nil : "有 \(unresolved) 个 Claude 候选进程暂时无法核实，启动门禁保持关闭；已核实目标仍可执行急停。"
        return ProcessInspection(targets: targets, failureReason: reason)
    }

    public static func inspect(settings: LockgateSettings) -> ProcessInspection {
        guard let processes = snapshot() else {
            return ProcessInspection(targets: [], failureReason: "无法读取系统进程列表，启动门禁保持关闭。")
        }
        // 巡检每 2 秒一次，绝大多数进程的路径和归属都没有变化：复用短时缓存的结论，
        // 判定规则与 `InstallationDiscovery.discover` 完全相同。
        let cache = InspectionCache.shared
        let installations = cache.installations(settings: settings, processes: processes)
        return evaluate(processes, settings: settings, installations: installations,
                        arguments: arguments, lifecycle: lifecycle, workingDirectory: workingDirectory,
                        canonical: cache.canonical)
    }

    /// 丢弃巡检缓存，下一次检查完全重新读取。用于用户主动发起的检查，以及系统唤醒之后。
    public static func invalidateInspectionCache() {
        InspectionCache.shared.reset()
    }

    /// 最近一次安装位置扫描找到的 Claude Code 命令，最多滞后 `InspectionCache.lifetime` 秒。
    /// 用于需要频繁读取的场合；启动 Claude Code 前请用 `claudeCommand(settings:)` 重新查找。
    public static func recentClaudeCommand(settings: LockgateSettings = LockgateSettings()) -> URL? {
        InspectionCache.shared.installedLocations(settings: settings).cliCommands.first
    }

    public static func inspectAllClaude(settings: LockgateSettings) -> ProcessInspection {
        var settings = settings
        settings.protectDesktop = true
        settings.protectCLI = true
        // 用户主动触发的全量急停：不使用缓存。
        invalidateInspectionCache()
        return inspect(settings: settings)
    }

    public static func protectedProcesses(settings: LockgateSettings) -> [ProcessIdentity]? {
        let result = inspect(settings: settings)
        return result.failureReason == nil ? result.targets : nil
    }
}

/// 用户自行添加、急停时一并终止的软件。只按内核给出的可执行路径匹配，不看进程名称：
/// `.app` 条目匹配应用包内的全部可执行文件（含辅助进程），其他条目只匹配这一个可执行文件。
public enum CustomStopTargets {
    public static let limit = 32

    public static func normalized(_ entries: [String]) -> [String] {
        var seen: Set<String> = []
        return entries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func validationError(_ entries: [String]) -> String? {
        if entries.count > limit { return "急停自定义软件最多添加 \(limit) 个。" }
        for path in entries {
            if !(path.hasPrefix("/") || path.hasPrefix("~/")) || path.contains("\0") || path.contains("\n") {
                return "急停自定义软件请填写绝对路径或以 ~/ 开头的路径。"
            }
        }
        return nil
    }

    public static func targets(in processes: [ProcessIdentity], entries: [String],
                               uid: UInt32 = getuid()) -> [ProcessIdentity] {
        var bundles: [String] = []
        var executables: Set<String> = []
        for entry in normalized(entries) where entry.hasPrefix("/") || entry.hasPrefix("~/") {
            let path = InstallationDiscovery.canonical(entry)
            if URL(fileURLWithPath: path).pathExtension.lowercased() == "app" {
                bundles.append(path + "/")
            } else {
                executables.insert(path)
            }
        }
        guard !bundles.isEmpty || !executables.isEmpty else { return [] }
        return processes.filter { identity in
            guard identity.uid == uid, identity.pid != getpid(), identity.executableVerified else { return false }
            return executables.contains(identity.executable)
                || bundles.contains { identity.executable.hasPrefix($0) }
        }
    }

    /// 读取当前进程列表并返回匹配的自定义软件进程；读不到进程列表时返回 nil。
    public static func inspect(settings: LockgateSettings) -> [ProcessIdentity]? {
        guard !settings.customStopApplications.isEmpty else { return [] }
        guard let processes = ProcessInspector.snapshot() else { return nil }
        return targets(in: processes, entries: settings.customStopApplications)
    }
}

public struct StopReport {
    public var stopped = 0
    public var failed = 0
    public var inspectionFailed = false
    public init() {}
}

public enum ProcessStopper {
    public static func stop(_ targets: [ProcessIdentity]) async -> StopReport {
        var report = StopReport()
        guard let current = ProcessInspector.snapshot() else { report.inspectionFailed = true; return report }
        let verified = targets.filter { target in
            target.executableVerified && current.contains(target) && target.uid == getuid() && target.pid != getpid()
        }
        for target in verified {
            if kill(target.pid, SIGTERM) != 0 && errno != ESRCH { report.failed += 1 }
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard let remaining = ProcessInspector.snapshot() else { report.inspectionFailed = true; return report }
        for target in verified {
            if remaining.contains(target) {
                if kill(target.pid, SIGKILL) != 0 && errno != ESRCH { report.failed += 1 }
            }
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard let final = ProcessInspector.snapshot() else { report.inspectionFailed = true; return report }
        report.stopped = verified.filter { target in
            !final.contains { $0.pid == target.pid && $0.uid == target.uid && $0.started == target.started }
        }.count
        report.failed = max(report.failed, verified.count - report.stopped)
        return report
    }
}

public enum ExitInspector {
    public static func configuration(transport: NetworkTransport) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = transport.proxyDictionary
        return config
    }

    public static func inspect(transport: NetworkTransport) async -> ExitHealth {
        switch await trace(host: "www.cloudflare.com", transport: transport).outcome {
        case .observed(let result): return .known(result)
        case .respondedWithoutTrace: return .unknown("出口服务未返回有效 IP 和地区；继续检测，不急停。")
        case .unreachable: return .unknown("网络不通或出口检测超时；继续检测，不急停。")
        }
    }

    /// 请求该域名自身的 Cloudflare trace，读取对方看到的来源 IP。
    /// 请求按该域名走代理分流规则，所以结果是访问这个域名时的出口；只有接入 Cloudflare 的域名能回显 IP，
    /// 其他域名只要返回了任意 HTTP 响应（TLS 已与该域名完成握手）就记为可连接。
    public static func inspect(domain: String, transport: NetworkTransport) async -> DomainProbeResult {
        guard let host = ProbeDomain.normalized(domain) else { return DomainProbeResult(outcome: .invalidDomain, latency: nil) }
        let (outcome, latency) = await trace(host: host, transport: transport)
        switch outcome {
        case .observed(let result): return DomainProbeResult(outcome: .observed(result), latency: latency)
        case .respondedWithoutTrace: return DomainProbeResult(outcome: .reachable, latency: latency)
        case .unreachable: return DomainProbeResult(outcome: .unreachable, latency: nil)
        }
    }

    private enum TraceOutcome {
        case observed(ExitObservation)
        /// 收到了 HTTP 响应，但不是有效的 Cloudflare trace。
        case respondedWithoutTrace
        case unreachable
    }

    private static func trace(host: String, transport: NetworkTransport) async -> (outcome: TraceOutcome, latency: TimeInterval) {
        let session = URLSession(configuration: configuration(transport: transport))
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://\(host)/cdn-cgi/trace")!)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let started = Date()
        do {
            // 不跟随重定向：跳到别的域名会走另一条分流规则，测到的就不是这个域名的出口。
            let (data, response) = try await session.data(for: request, delegate: RejectRedirects())
            let latency = Date().timeIntervalSince(started)
            guard let response = response as? HTTPURLResponse else { return (.unreachable, latency) }
            guard response.statusCode == 200, response.url?.host?.lowercased() == host, data.count < 16_384,
                  let text = String(data: data, encoding: .utf8), let result = ExitObservation.parse(text) else {
                return (.respondedWithoutTrace, latency)
            }
            return (.observed(result), latency)
        } catch {
            return (.unreachable, Date().timeIntervalSince(started))
        }
    }
}

public struct DomainProbeResult: Equatable {
    public enum Outcome: Equatable {
        /// 接入 Cloudflare，回显了出口 IP。
        case observed(ExitObservation)
        /// 有 HTTP 响应但未接入 Cloudflare，无法回显 IP。
        case reachable
        case unreachable
        case invalidDomain
    }

    public let outcome: Outcome
    /// 请求耗时（秒），仅在收到响应时有值。
    public let latency: TimeInterval?

    public init(outcome: Outcome, latency: TimeInterval?) {
        self.outcome = outcome
        self.latency = latency
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum ProbeDomain {
    /// 推荐检测清单，与 cleanip.io/claude 实际探测的域名一致。
    public static let recommended = [
        "claude.ai", "api.anthropic.com", "platform.claude.com", "anthropic.com", "claude.com",
        "claudeusercontent.com", "claude.app", "clau.de", "claude.dev", "claude.site", "claudeacademy.com",
        "claude.new", "antspace.dev", "claudepages.dev", "claudestudio.com", "anthropic.auth0.com",
        "hcaptcha.com", "challenges.cloudflare.com", "withpersona.com", "yoti.com",
    ]

    /// 拆分批量输入（换行、空白、中英文逗号、分号、顿号均可分隔），返回去重后的规范化域名和无法识别的条目，均保持原顺序。
    public static func parseList(_ text: String) -> (domains: [String], invalid: [String]) {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;，；、"))
        var domains: [String] = []
        var invalid: [String] = []
        for token in text.components(separatedBy: separators) where !token.isEmpty {
            if let domain = normalized(token) {
                if !domains.contains(domain) { domains.append(domain) }
            } else if !invalid.contains(token) {
                invalid.append(token)
            }
        }
        return (domains, invalid)
    }

    /// 接受 `withpersona.com`、`https://withpersona.com/path` 等写法，返回小写主机名；IP、单段名称和非 ASCII 域名返回 nil。
    public static func normalized(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let components = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed)
        guard let components, components.scheme == "https" || components.scheme == "http",
              components.user == nil, components.password == nil, components.port == nil,
              var host = components.host, !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.count <= 253, labels.count >= 2,
              let last = labels.last, !last.allSatisfy(\.isNumber) else { return nil }
        for label in labels {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { return nil }
        }
        return host
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
