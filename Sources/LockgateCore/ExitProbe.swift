import Foundation
import Darwin

// 出口探针：macOS 与 iOS 共用。这里只发请求、解析结果，不读取任何系统代理或路由状态。

public enum IPAddress {
    public static func normalized(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if inet_pton(AF_INET, value, &ipv4) == 1 {
            guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else if inet_pton(AF_INET6, value, &ipv6) == 1 {
            guard inet_ntop(AF_INET6, &ipv6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        } else {
            return nil
        }
        return String(cString: buffer)
    }

    public static func isPublic(_ value: String) -> Bool {
        guard let normalized = normalized(value) else { return false }
        if normalized.contains(":") {
            guard let first = normalized.split(separator: ":").first,
                  let prefix = UInt16(first, radix: 16) else { return false }
            return (0x2000...0x3fff).contains(prefix) && !normalized.hasPrefix("2001:db8:")
        }
        let bytes = normalized.split(separator: ".").compactMap { Int($0) }
        guard bytes.count == 4 else { return false }
        return !(bytes[0] == 0 || bytes[0] == 10 || bytes[0] == 127 || bytes[0] >= 224
            || (bytes[0] == 169 && bytes[1] == 254)
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 100 && (64...127).contains(bytes[1]))
            || (bytes[0] == 198 && (18...19).contains(bytes[1])))
    }
}

/// 出口规则里只看出口本身的部分：指定出口 IP 与目标地区。macOS 的门禁和 iOS 的出口检测共用，两边的判断和措辞因此一致。
public enum ExitRule {
    /// 指定的出口 IP 写法不对时返回原因。
    public static func pinError(_ value: String) -> String? {
        if IPAddress.normalized(value) == nil { return "请输入有效的公网 IPv4 或 IPv6 地址，不包含端口。" }
        if !IPAddress.isPublic(value) { return "指定出口应为公网地址，不能使用本机、局域网或 Fake-IP 地址。" }
        return nil
    }

    /// 原因里怎么称呼这个出口：所有参考域名都测到、而且走同一个出口时写「出口」；
    /// 出口不同或有域名没测到时写明是哪个域名，方便对照代理的分流规则，也不会把「这个域名不符」读成「整体出口不符」。
    public static func subject(host: String, observedIPs: [String], expected: Int) -> String {
        let uniform = observedIPs.count == expected && Set(observedIPs).count <= 1
        return uniform || host.isEmpty ? "出口" : "访问 \(host) 的出口"
    }

    public enum Verdict: Equatable, Sendable {
        /// 每个参考域名都测到了，出口都符合规则。
        case pass
        /// 有出口确认不符合规则；附原因。
        case violation(String)
        /// 有参考域名没测到，已测到的都符合规则：不能算通过。
        case incomplete
    }

    /// 按各参考域名的出口逐个判定，规则与 macOS 的门禁一致：任何一个确认不符就是不符合，
    /// 即使别的域名没测到；全部测到且都符合才算通过。`observed` 按 `hosts` 的顺序给出已测到的出口。
    public static func verdict(hosts: [String], observed: [(host: String, observation: ExitObservation)],
                               country: String?, pinnedIP: String?) -> Verdict {
        let ips = observed.map(\.observation.ip)
        for (host, observation) in observed {
            let name = subject(host: host, observedIPs: ips, expected: hosts.count)
            if let reason = violation(of: observation, subject: name, country: country, pinnedIP: pinnedIP) {
                return .violation(reason)
            }
        }
        return observed.count == hosts.count && !hosts.isEmpty ? .pass : .incomplete
    }

    /// 这个出口不符合规则时返回原因。`pinnedIP` 为 nil 表示没有指定出口 IP，`country` 为 nil 表示不比较地区。
    public static func violation(of observation: ExitObservation, subject: String = "出口",
                                 country: String?, pinnedIP: String?) -> String? {
        if let pinnedIP, IPAddress.normalized(pinnedIP) != IPAddress.normalized(observation.ip) {
            return "\(subject) IP 与手动指定的地址不一致。"
        }
        if let country, observation.country != country {
            return "\(subject)地区为 \(observation.country)，目标地区为 \(country)。"
        }
        return nil
    }
}

public struct ExitObservation: Equatable, Sendable {
    public let ip: String
    public let country: String
    public let timestamp: Date

    public init(ip: String, country: String, timestamp: Date = Date()) {
        self.ip = ip
        self.country = country
        self.timestamp = timestamp
    }

    public static func parse(_ text: String, now: Date = Date()) -> ExitObservation? {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            if fields[pair[0]] != nil { return nil }
            fields[pair[0]] = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let rawIP = fields["ip"], let ip = IPAddress.normalized(rawIP),
              IPAddress.isPublic(ip), let country = fields["loc"],
              country.count == 2, country != "XX", country != "T1",
              country.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return ExitObservation(ip: ip, country: country, timestamp: now)
    }
}

public enum ExitInspector {
    /// 判定出口用的参考域名：Claude Code 与 Claude 桌面版实际访问的域名（接口、网页与登录、控制台与令牌刷新）。
    /// 它们都接入 Cloudflare，`/cdn-cgi/trace` 由 Cloudflare 的边缘节点直接回应，回显的就是访问这个域名时对方看到的来源 IP 和地区。
    /// 用它们而不是别的 Cloudflare 站点：代理按域名分流时，测到的才是 Claude 的流量实际走的出口。
    /// 与 `SystemProxyParser` 里受保护的 Claude 域名保持一致。
    public static let referenceHosts = ["api.anthropic.com", "claude.ai", "platform.claude.com"]

    /// 只显示一个「当前出口」时用的域名。
    public static var referenceHost: String { referenceHosts[0] }

    /// 不带缓存和 Cookie 的一次性会话。`proxy` 为 nil 时按系统当前的网络设置（含 VPN）发出请求。
    ///
    /// 这一组函数的 `proxy` 都没有默认值：Mac 版必须明确传入已确认的代理，漏写时无法编译，而不是悄悄走系统默认路径。
    public static func configuration(proxy: [AnyHashable: Any]?) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCache = nil
        if let proxy { config.connectionProxyDictionary = proxy }
        return config
    }

    /// 请求该域名自身的 Cloudflare trace，读取对方看到的来源 IP。
    /// 请求按该域名走代理分流规则，所以结果是访问这个域名时的出口；只有接入 Cloudflare 的域名能回显 IP，
    /// 其他域名只要返回了任意 HTTP 响应（TLS 已与该域名完成握手）就记为可连接。
    public static func inspect(domain: String, proxy: [AnyHashable: Any]?) async -> DomainProbeResult {
        guard let host = ProbeDomain.normalized(domain) else { return DomainProbeResult(outcome: .invalidDomain, latency: nil) }
        let (outcome, latency) = await trace(host: host, proxy: proxy)
        switch outcome {
        case .observed(let result): return DomainProbeResult(outcome: .observed(result), latency: latency)
        case .respondedWithoutTrace: return DomainProbeResult(outcome: .reachable, latency: latency)
        case .unreachable: return DomainProbeResult(outcome: .unreachable, latency: nil)
        }
    }

    /// 依次检测一批域名。数量不限，但同时最多 `concurrency` 个请求，避免列表很长时一次性打出大量连接。
    /// 每完成一个域名就调用一次 `progress`，供界面逐条显示。
    public static func inspect(domains: [String], proxy: [AnyHashable: Any]?, concurrency: Int = 8,
                               progress: ((String, DomainProbeResult) async -> Void)? = nil) async -> [String: DomainProbeResult] {
        await withTaskGroup(of: (String, DomainProbeResult).self) { group in
            var pending = domains.makeIterator()
            func enqueueNext() {
                guard let domain = pending.next() else { return }
                group.addTask { (domain, await inspect(domain: domain, proxy: proxy)) }
            }
            for _ in 0..<max(1, concurrency) { enqueueNext() }
            var collected: [String: DomainProbeResult] = [:]
            for await (domain, result) in group {
                collected[domain] = result
                enqueueNext()
                await progress?(domain, result)
            }
            return collected
        }
    }

    enum TraceOutcome {
        case observed(ExitObservation)
        /// 收到了 HTTP 响应，但不是有效的 Cloudflare trace。
        case respondedWithoutTrace
        case unreachable
    }

    static func trace(host: String, proxy: [AnyHashable: Any]?) async -> (outcome: TraceOutcome, latency: TimeInterval) {
        let session = URLSession(configuration: configuration(proxy: proxy))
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

public struct DomainProbeResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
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

    /// 把批量输入并入已有列表。返回要追加的域名、无法识别的条目（供界面保留修改）和提示；全部添加成功时提示为 nil。
    public static func merge(_ text: String, into existing: [String]) -> (added: [String], invalid: [String], message: String?) {
        let parsed = parseList(text)
        let added = parsed.domains.filter { !existing.contains($0) }
        let duplicates = parsed.domains.count - added.count
        var parts: [String] = []
        if !added.isEmpty, duplicates > 0 || !parsed.invalid.isEmpty { parts.append("已添加 \(added.count) 个") }
        if duplicates > 0 { parts.append("\(duplicates) 个已在列表中") }
        if !parsed.invalid.isEmpty { parts.append("\(parsed.invalid.count) 个格式无效：\(parsed.invalid.joined(separator: "、"))") }
        if parsed.domains.isEmpty, parsed.invalid.isEmpty { parts.append("没有可添加的域名") }
        return (added, parsed.invalid, parts.isEmpty ? nil : parts.joined(separator: "；") + "。")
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
