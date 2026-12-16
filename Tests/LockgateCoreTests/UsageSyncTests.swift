import XCTest
@testable import LockgateCore

/// 拦截同步请求的假服务端：按与真实服务端相同的规则记住每台机器各天的哈希。
private final class StubServer: URLProtocol {
    struct Call { var method: String; var path: String; var days: [String] }

    static let lock = NSLock()
    nonisolated(unsafe) static var calls: [Call] = []
    nonisolated(unsafe) static var names: [String: String] = [:]
    nonisolated(unsafe) static var hashes: [String: [String: String]] = [:]
    nonisolated(unsafe) static var token = "stub-token-0123456789"
    /// 不为 nil 时所有请求都返回这个状态码。
    nonisolated(unsafe) static var failure: (status: Int, body: String)?

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        calls = []
        names = [:]
        hashes = [:]
        failure = nil
    }

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func body() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override func startLoading() {
        let (status, reply) = respond()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func respond() -> (Int, String) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)" else {
            return (401, #"{"error":"unauthorized"}"#)
        }
        if let failure = Self.failure { return (failure.status, failure.body) }
        if method == "GET", path.hasSuffix("/v1/ping") {
            Self.calls.append(Call(method: method, path: path, days: []))
            return (200, #"{"service":"lockgate-usage","version":1}"#)
        }
        let device = (path as NSString).lastPathComponent
        switch method {
        case "GET":
            Self.calls.append(Call(method: method, path: path, days: []))
            let state = RemoteDeviceState(name: Self.names[device], days: Self.hashes[device] ?? [:])
            return (200, String(decoding: try! JSONEncoder().encode(state), as: UTF8.self))
        case "PUT":
            struct Upload: Decodable { var name: String; var days: [String: SyncedUsageDay] }
            guard let upload = try? JSONDecoder().decode(Upload.self, from: body()) else { return (400, #"{"error":"invalid JSON body"}"#) }
            Self.calls.append(Call(method: method, path: path, days: upload.days.keys.sorted()))
            Self.names[device] = upload.name
            for (day, content) in upload.days { Self.hashes[device, default: [:]][day] = content.hash }
            return (200, #"{"stored":\#(Self.hashes[device]?.count ?? 0)}"#)
        default:
            return (405, #"{"error":"method not allowed"}"#)
        }
    }
}

final class UsageSyncTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    private func day(_ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day))!
    }

    private func sample(day: Int, agent: UsageAgent = .claudeCode, model: String = "claude-opus-5-5",
                        project: String = "/Users/someone/work/app", session: String = "s1", subagent: String? = nil,
                        input: Int = 100, output: Int = 10) -> UsageSample {
        UsageSample(key: UsageBucketKey(agent: agent, model: model, project: project, session: session,
                                        subagent: subagent, day: self.day(day)),
                    counts: TokenCounts(input: input, output: output), dedupeID: nil)
    }

    private func ledger(_ samples: [UsageSample]) -> UsageLedger {
        var ledger = UsageLedger()
        for sample in samples { ledger.add(sample, source: "test") }
        return ledger
    }

    // MARK: 上传内容

    func testSyncDaysGroupBySessionlessKeysAndUseLocalCalendarDates() throws {
        let days = ledger([
            sample(day: 15, session: "s1"),
            sample(day: 15, session: "s2", input: 50, output: 5),               // 同一天同模型的另一个会话：并成一行
            sample(day: 15, project: "/Users/someone/other/app"),               // 另一路径下同名目录：按目录名合并
            sample(day: 15, subagent: "Explore", input: 7, output: 1),
            sample(day: 16, agent: .codex, model: "gpt-6.2-sol", project: ""),
        ]).syncDays(includeProjects: true, timeZone: calendar.timeZone)

        XCTAssertEqual(Set(days.keys), ["2026-12-15", "2026-12-16"])
        let first = try XCTUnwrap(days["2026-12-15"]).rows
        XCTAssertEqual(first.count, 2)
        let main = try XCTUnwrap(first.first { $0.subagent == nil })
        XCTAssertEqual(main.project, "app")
        XCTAssertEqual(main.counts, TokenCounts(input: 250, output: 25))
        XCTAssertEqual(try XCTUnwrap(main.cost), PriceTable().cost(model: "claude-opus-5-5", counts: main.counts)!, accuracy: 1e-12)
        XCTAssertEqual(first.first { $0.subagent == "Explore" }?.counts, TokenCounts(input: 7, output: 1))
        XCTAssertEqual(days["2026-12-16"]?.rows.first?.agent, "codex")
    }

    func testProjectNamesAreOnlyUploadedWhenEnabled() {
        let source = ledger([sample(day: 15), sample(day: 15, project: "/Users/someone/work/secret-client")])
        let hidden = source.syncDays(includeProjects: false, timeZone: calendar.timeZone)
        XCTAssertEqual(hidden["2026-12-15"]?.rows.map(\.project), [""])
        XCTAssertEqual(hidden["2026-12-15"]?.rows.first?.counts.input, 200)
        let encoded = String(decoding: try! JSONEncoder().encode(hidden), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret-client"))
        XCTAssertFalse(encoded.contains("someone"))

        let shown = source.syncDays(includeProjects: true, timeZone: calendar.timeZone)
        XCTAssertEqual(Set(shown["2026-12-15"]?.rows.map(\.project) ?? []), ["app", "secret-client"])
        // 完整路径（含用户名）始终不上传。
        XCTAssertFalse(String(decoding: try! JSONEncoder().encode(shown), as: UTF8.self).contains("someone"))
    }

    func testUnknownModelsHaveNoCostAndZeroBucketsAreSkipped() {
        let days = ledger([sample(day: 15, model: "mystery-model"), sample(day: 16, input: 0, output: 0)])
            .syncDays(includeProjects: false, timeZone: calendar.timeZone)
        XCTAssertEqual(Array(days.keys), ["2026-12-15"])
        XCTAssertNil(days["2026-12-15"]?.rows.first?.cost)
        XCTAssertFalse(String(decoding: try! JSONEncoder().encode(days), as: UTF8.self).contains("cost"))
    }

    func testHashIsStableAcrossInsertionOrderAndChangesWithContent() {
        let samples = (0..<40).map { index in
            sample(day: 15, model: index % 2 == 0 ? "claude-opus-5-5" : "claude-fable-5-2",
                   project: "/p/\(index % 5)", session: "s\(index)", input: 1000 + index * 37, output: index)
        }
        let forward = ledger(samples).syncDays(includeProjects: true, timeZone: calendar.timeZone)["2026-12-15"]
        let backward = ledger(samples.reversed()).syncDays(includeProjects: true, timeZone: calendar.timeZone)["2026-12-15"]
        XCTAssertEqual(forward, backward)
        XCTAssertEqual(forward?.hash.count, 16)

        let more = ledger(samples + [sample(day: 15, input: 1)]).syncDays(includeProjects: true, timeZone: calendar.timeZone)["2026-12-15"]
        XCTAssertNotEqual(forward?.hash, more?.hash)
        // 换了价格表，费用变了，也要重新上传。
        let repriced = ledger(samples).syncDays(
            prices: PriceTable(overrides: ["claude-opus-5-5": ModelPrice(input: 1, output: 1, cacheRead: 1)]),
            includeProjects: true, timeZone: calendar.timeZone)["2026-12-15"]
        XCTAssertNotEqual(forward?.hash, repriced?.hash)
    }

    func testDayKeysRoundTrip() {
        XCTAssertEqual(UsageSyncDay.key(for: day(5), timeZone: calendar.timeZone), "2026-12-05")
        XCTAssertEqual(UsageSyncDay.date(for: "2026-12-05", timeZone: calendar.timeZone), day(5))
        XCTAssertNil(UsageSyncDay.date(for: "2026-12", timeZone: calendar.timeZone))
        XCTAssertNil(UsageSyncDay.date(for: "yesterday!", timeZone: calendar.timeZone))
    }

    // MARK: 汇总显示

    private var threeMachines: SyncedUsage {
        func row(_ agent: String, _ model: String, project: String = "", subagent: String? = nil,
                 input: Int, cost: Double?) -> SyncedUsageRow {
            SyncedUsageRow(agent: agent, model: model, project: project, subagent: subagent,
                           counts: TokenCounts(input: input), cost: cost)
        }
        return SyncedUsage(devices: [
            SyncedDevice(id: "a", name: "A", days: [
                "2026-12-14": [row("claudeCode", "claude-opus-5-5", project: "app", input: 100, cost: 1)],
                "2026-12-16": [row("claudeCode", "claude-opus-5-5", project: "app", input: 300, cost: 3),
                               row("codex", "gpt-6.2-sol", input: 50, cost: 0.5)],
            ]),
            SyncedDevice(id: "b", name: "B", days: [
                "2026-12-16": [row("claudeCode", "claude-opus-5-5", project: "app", input: 200, cost: 2),
                               row("claudeCode", "mystery-model", project: "lab", subagent: "Explore", input: 40, cost: nil)],
            ]),
            SyncedDevice(id: "c", name: "C", days: [:]),
        ])
    }

    func testSummaryCombinesMachinesAndListsIdleOnes() {
        let summary = threeMachines.summary()
        XCTAssertEqual(summary.total.total, 690)
        XCTAssertEqual(summary.cost, 6.5, accuracy: 1e-9)
        XCTAssertEqual(summary.unpriced, 40)
        XCTAssertEqual(summary.points.reduce(0) { $0 + $1.unpriced }, 40)
        XCTAssertEqual(summary.devices.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(summary.devices.map(\.counts.total), [450, 240, 0])
        XCTAssertEqual(summary.agents.map(\.name), ["Claude Code", "Codex"])
        // 同一模型、同名项目跨机器合并。
        XCTAssertEqual(summary.models.first?.name, "claude-opus-5-5")
        XCTAssertEqual(summary.models.first?.counts.total, 600)
        XCTAssertEqual(summary.projects.first { $0.id == "claudeCode/app" }?.counts.total, 600)
        XCTAssertEqual(summary.projects.first { $0.id == "codex/" }?.agent, .codex)
        XCTAssertEqual(summary.models.first?.agent, .claudeCode)
        // 子代理只统计 Claude Code：主会话的标识为空。
        XCTAssertEqual(summary.subagents.map(\.id), ["", "Explore"])
        XCTAssertEqual(summary.subagents.map(\.counts.total), [600, 40])
        // 逐日按 agent 合计，跨机器合并。
        XCTAssertEqual(summary.days.map(\.id), ["2026-12-14/claudeCode", "2026-12-16/claudeCode", "2026-12-16/codex"])
        XCTAssertEqual(summary.days.map(\.tokens), [100, 540, 50])
        XCTAssertEqual(summary.days[1].cost, 5, accuracy: 1e-9)
        XCTAssertEqual(summary.days[1].unpriced, 40)
        XCTAssertEqual(summary.models.first { $0.name == "mystery-model" }?.unpriced, 40)
        XCTAssertEqual(summary.points.map(\.id), ["2026-12-14/a", "2026-12-16/a", "2026-12-16/b"])
        XCTAssertEqual(threeMachines.firstDay, "2026-12-14")
    }

    func testSummaryFiltersByDateAndMachine() {
        let recent = threeMachines.summary(since: "2026-12-15")
        XCTAssertEqual(recent.total.total, 590)
        XCTAssertEqual(recent.devices.count, 3)
        XCTAssertEqual(threeMachines.summary(since: "2026-12-14", until: "2026-12-14").total.total, 100)
        // 日期范围同样作用于逐日与子代理明细。
        XCTAssertEqual(recent.days.map(\.id), ["2026-12-16/claudeCode", "2026-12-16/codex"])
        XCTAssertEqual(recent.subagents.map(\.counts.total), [500, 40])
        XCTAssertEqual(threeMachines.summary(until: "2026-12-14").subagents.map(\.counts.total), [100])

        let onlyB = threeMachines.summary(device: "b")
        XCTAssertEqual(onlyB.total.total, 240)
        XCTAssertEqual(onlyB.devices.map(\.id), ["b"])
        XCTAssertEqual(onlyB.points.map(\.device), ["b"])
        XCTAssertEqual(onlyB.days.map(\.tokens), [240])
        XCTAssertEqual(onlyB.subagents.map(\.id), ["", "Explore"])
    }

    func testSummaryKeepsAgentsApartAndToleratesUnknownOnes() {
        let usage = SyncedUsage(devices: [SyncedDevice(id: "a", name: "A", days: ["2026-12-16": [
            SyncedUsageRow(agent: "claudeCode", model: "m1", project: "app", counts: TokenCounts(input: 10), cost: 1),
            SyncedUsageRow(agent: "codex", model: "m2", project: "app", subagent: "worker", counts: TokenCounts(input: 20), cost: 2),
            SyncedUsageRow(agent: "somethingNew", model: "m3", project: "app", counts: TokenCounts(input: 5), cost: nil),
        ]])])
        let summary = usage.summary()
        XCTAssertEqual(summary.total.total, 35)
        // 同名项目按 agent 分开。
        XCTAssertEqual(summary.projects.map(\.id), ["codex/app", "claudeCode/app", "somethingNew/app"])
        XCTAssertEqual(summary.projects.map(\.agent), [.codex, .claudeCode, nil])
        // 子代理只统计 Claude Code，其他 agent 即使带了这个字段也不算。
        XCTAssertEqual(summary.subagents.map(\.id), [""])
        XCTAssertEqual(summary.subagents.map(\.counts.total), [10])
        // 新版 Mac 上传了这一版不认识的 agent：照样计入合计与逐日，只是没有对应的已知 agent。
        XCTAssertNil(summary.models.first { $0.name == "m3" }?.agent)
        XCTAssertEqual(summary.days.map(\.id), ["2026-12-16/claudeCode", "2026-12-16/codex", "2026-12-16/somethingNew"])
        XCTAssertEqual(summary.unpriced, 5)
    }

    func testServerReplyDecodesWithMissingOptionalFields() throws {
        let json = """
        {"devices":[{"id":"a","name":"书房的 Mac","updated":1800000000,"days":{"2026-12-16":[
          {"agent":"claudeCode","model":"claude-opus-5-5","input":5,"output":1,"cost":0.25,"futureField":true},
          {"agent":"somethingNew","model":"m"}]}}]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let usage = try decoder.decode(SyncedUsage.self, from: Data(json.utf8))
        XCTAssertEqual(usage.devices.first?.updated, Date(timeIntervalSince1970: 1_800_000_000))
        let rows = try XCTUnwrap(usage.devices.first?.days["2026-12-16"])
        XCTAssertEqual(rows[0].counts, TokenCounts(input: 5, output: 1))
        XCTAssertEqual(rows[1].agentName, "somethingNew")
        XCTAssertEqual(rows[1].counts.total, 0)
        XCTAssertNil(rows[1].cost)
    }

    // MARK: 出口规则（macOS 与 iOS 共用）

    func testExitRuleVerdictMatchesTheGateAcrossReferenceHosts() {
        let hosts = ["api.anthropic.com", "claude.ai"]
        let tokyo = ExitObservation(ip: "8.8.8.8", country: "JP")
        let other = ExitObservation(ip: "9.9.9.9", country: "JP")
        let abroad = ExitObservation(ip: "9.9.9.9", country: "HK")
        func verdict(_ observed: [(host: String, observation: ExitObservation)], country: String? = "JP",
                     pin: String? = nil) -> ExitRule.Verdict {
            ExitRule.verdict(hosts: hosts, observed: observed, country: country, pinnedIP: pin)
        }
        XCTAssertEqual(verdict([(hosts[0], tokyo), (hosts[1], tokyo)]), .pass)
        // 同地区不同节点：不指定 IP 时通过，指定后不符，并写明是哪个域名。
        XCTAssertEqual(verdict([(hosts[0], tokyo), (hosts[1], other)]), .pass)
        XCTAssertEqual(verdict([(hosts[0], tokyo), (hosts[1], other)], pin: "8.8.8.8"),
                       .violation("访问 claude.ai 的出口 IP 与手动指定的地址不一致。"))
        XCTAssertEqual(verdict([(hosts[0], tokyo), (hosts[1], tokyo)], pin: " 8.8.8.8 "), .pass)
        // 地区不符；所有域名走同一个出口时不点名。
        XCTAssertEqual(verdict([(hosts[0], tokyo), (hosts[1], abroad)]), .violation("访问 claude.ai 的出口地区为 HK，目标地区为 JP。"))
        XCTAssertEqual(verdict([(hosts[0], abroad), (hosts[1], abroad)]), .violation("出口地区为 HK，目标地区为 JP。"))
        // 有域名没测到：已测到的符合时不算通过，不符时照样是不符合。
        XCTAssertEqual(verdict([(hosts[0], tokyo)]), .incomplete)
        XCTAssertEqual(verdict([(hosts[1], abroad)]), .violation("访问 claude.ai 的出口地区为 HK，目标地区为 JP。"))
        XCTAssertEqual(verdict([]), .incomplete)
        // 不比较地区、只指定 IP。
        XCTAssertEqual(verdict([(hosts[0], abroad), (hosts[1], abroad)], country: nil, pin: "9.9.9.9"), .pass)
        // IPv6 写法不同但是同一个地址。
        let v6 = ExitObservation(ip: "2606:4700:0:0:0:0:0:1111", country: "JP")
        XCTAssertEqual(verdict([(hosts[0], v6), (hosts[1], v6)], pin: "2606:4700::1111"), .pass)
    }

    func testPinnedExitMustBeAPublicAddress() {
        XCTAssertNil(ExitRule.pinError("8.8.8.8"))
        XCTAssertNil(ExitRule.pinError("2606:4700::1111"))
        XCTAssertEqual(ExitRule.pinError(""), "请输入有效的公网 IPv4 或 IPv6 地址，不包含端口。")
        XCTAssertEqual(ExitRule.pinError("8.8.8.8:443"), "请输入有效的公网 IPv4 或 IPv6 地址，不包含端口。")
        XCTAssertEqual(ExitRule.pinError("192.168.1.2"), "指定出口应为公网地址，不能使用本机、局域网或 Fake-IP 地址。")
        XCTAssertEqual(ExitRule.pinError("198.18.0.1"), "指定出口应为公网地址，不能使用本机、局域网或 Fake-IP 地址。")
    }

    // MARK: 服务器地址

    func testServerAddressValidation() {
        let token = "stub-token-0123456789"
        XCTAssertEqual(UsageSyncServer(address: " https://usage.example.com/ ", token: token)?.baseURL.absoluteString,
                       "https://usage.example.com")
        XCTAssertEqual(UsageSyncServer(address: "https://example.com/lockgate/", token: " \(token)\n")?.token, token)
        for local in ["http://192.168.1.20:8787", "http://100.101.102.103:8787", "http://localhost:8787",
                      "http://[fd7a:115c:a1e0::1]:8787", "http://nas.local:8787", "http://homeserver:8787"] {
            XCTAssertNotNil(UsageSyncServer(address: local, token: token), local)
        }
        // 纯数字或十六进制的主机名是 IP 地址的另一种写法（134744072 即 8.8.8.8），不算本地名字。
        for bad in ["http://134744072", "http://0x8080808", "http://017700000001",
                    "", "usage.example.com", "ftp://usage.example.com", "http://usage.example.com",
                    "https://", "https://user:pass@example.com", "https://example.com/?a=1"] {
            XCTAssertNil(UsageSyncServer(address: bad, token: token), bad)
        }
        XCTAssertNil(UsageSyncServer(address: "https://usage.example.com", token: ""))
        XCTAssertNil(UsageSyncServer(address: "https://usage.example.com", token: "has space"))
        XCTAssertNil(UsageSyncServer(address: "https://usage.example.com", token: "令牌"))
    }

    // MARK: 同步请求

    private func client(token: String = StubServer.token) -> UsageSyncClient {
        UsageSyncClient(server: UsageSyncServer(address: "https://usage.test/base", token: token)!, session: StubServer.session)
    }

    private func content(_ input: Int) -> SyncedUsageDay {
        SyncedUsageDay(rows: [SyncedUsageRow(agent: "claudeCode", model: "claude-opus-5-5", counts: TokenCounts(input: input), cost: 1)])
    }

    func testDayKeysAreGregorianWhateverTheSystemCalendarIs() {
        // 2026-12-16 在佛历里是 2569 年；同步用的写法不能跟着变。
        let tokyo = calendar.timeZone
        XCTAssertEqual(UsageSyncDay.calendar(timeZone: tokyo).identifier, .gregorian)
        let noon = day(16).addingTimeInterval(12 * 3600)
        XCTAssertEqual(UsageSyncDay.key(for: noon, timeZone: tokyo), "2026-12-16")
        XCTAssertEqual(UsageSyncDay.key(daysBack: 0, from: noon, timeZone: tokyo), "2026-12-16")
        XCTAssertEqual(UsageSyncDay.key(daysBack: 6, from: noon, timeZone: tokyo), "2026-12-10")
        XCTAssertEqual(UsageSyncDay.key(daysBack: 16, from: noon, timeZone: tokyo), "2026-11-30")
        // 同一时刻在不同的时区属于不同的日期。
        XCTAssertEqual(UsageSyncDay.key(for: day(16), timeZone: TimeZone(identifier: "America/Los_Angeles")!), "2026-12-15")
    }

    func testHomeDirectoryAndBlankModelsAreNotUploadedAsIs() throws {
        let source = ledger([
            sample(day: 15, project: "/Users/someone"),
            sample(day: 15, project: "/Users/someone/work/alpha"),
            sample(day: 15, model: " ", project: "/Users/someone/work/alpha"),
        ])
        let rows = try XCTUnwrap(source.syncDays(includeProjects: true, timeZone: calendar.timeZone, home: "/Users/someone/")["2026-12-15"]).rows
        // 在用户目录里直接运行的会话记为 ~，不上传目录名（通常就是用户名）。
        XCTAssertEqual(Set(rows.map(\.project)), ["~", "alpha"])
        XCTAssertFalse(rows.contains { $0.project == "someone" })
        // 空的模型名记为 unknown，服务端不会因此拒收这一天。
        XCTAssertTrue(rows.contains { $0.model == "unknown" })
        XCTAssertFalse(rows.contains { $0.model.trimmingCharacters(in: .whitespaces).isEmpty })
    }

    func testPushUploadsOnlyWhatTheServerLacks() async throws {
        StubServer.reset()
        var days = ["2026-12-14": content(1), "2026-12-15": content(2), "2026-12-16": content(3)]

        // 第一次：先查询服务端状态，再上传全部。
        var uploaded = try await client().push(device: "device-aaaa", name: "Mac A", days: days)
        XCTAssertEqual(uploaded, 3)
        XCTAssertEqual(StubServer.calls.map(\.method), ["GET", "PUT"])
        XCTAssertEqual(StubServer.calls.last?.path, "/base/v1/devices/device-aaaa")

        // 内容没变：只查询，不上传。每次都查询，服务端不可用时才能发现。
        StubServer.calls = []
        uploaded = try await client().push(device: "device-aaaa", name: "Mac A", days: days)
        XCTAssertEqual(uploaded, 0)
        XCTAssertEqual(StubServer.calls.map(\.method), ["GET"])

        // 今天有新用量：只上传今天。
        StubServer.calls = []
        days["2026-12-16"] = content(30)
        uploaded = try await client().push(device: "device-aaaa", name: "Mac A", days: days)
        XCTAssertEqual(uploaded, 1)
        XCTAssertEqual(StubServer.calls.filter { $0.method == "PUT" }.map(\.days), [["2026-12-16"]])

        // 只改了名称：发一次不带日期的请求。
        StubServer.calls = []
        uploaded = try await client().push(device: "device-aaaa", name: "书房的 Mac", days: days)
        XCTAssertEqual(uploaded, 0)
        XCTAssertEqual(StubServer.calls.filter { $0.method == "PUT" }.map(\.days), [[]])
        XCTAssertEqual(StubServer.names["device-aaaa"], "书房的 Mac")
    }

    func testPushSplitsLargeBacklogsAndRestoresADeletedDevice() async throws {
        StubServer.reset()
        var days: [String: SyncedUsageDay] = [:]
        for index in 0..<(UsageSyncClient.daysPerUpload * 2 + 5) {
            days[UsageSyncDay.key(for: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400), timeZone: calendar.timeZone)] = content(index + 1)
        }
        let uploaded = try await client().push(device: "device-aaaa", name: "Mac A", days: days)
        XCTAssertEqual(uploaded, days.count)
        let batches = StubServer.calls.filter { $0.method == "PUT" }.map(\.days)
        XCTAssertEqual(batches.map(\.count), [60, 60, 5])
        // 较新的日期先上传。
        XCTAssertEqual(batches.first?.max(), days.keys.max())
        XCTAssertEqual(batches.last?.min(), days.keys.min())
        XCTAssertEqual(StubServer.hashes["device-aaaa"]?.count, days.count)

        // 服务端的记录被删除（例如在 iOS 上删掉了这台机器）：本机没有任何变化，下一次同步也会补传全部日期。
        StubServer.hashes = [:]
        let restored = try await client().push(device: "device-aaaa", name: "Mac A", days: days)
        XCTAssertEqual(restored, days.count)
        XCTAssertEqual(StubServer.hashes["device-aaaa"]?.count, days.count)
    }

    func testErrorsAreReportedInPlainLanguage() async {
        StubServer.reset()
        do {
            try await client(token: "wrong-token-0123456789").ping()
            XCTFail("错误的令牌应当被拒绝")
        } catch {
            XCTAssertEqual(error as? UsageSyncError, .unauthorized)
            XCTAssertEqual(error.localizedDescription, "访问令牌不正确。")
        }
        StubServer.failure = (409, #"{"error":"too many devices"}"#)
        do {
            _ = try await client().upload(device: "device-aaaa", name: "Mac", days: [:])
            XCTFail("服务端拒绝时应当报错")
        } catch {
            XCTAssertEqual(error as? UsageSyncError, .rejected(status: 409, message: "too many devices"))
        }
        StubServer.failure = (200, "<html>not this service</html>")
        do {
            try await client().ping()
            XCTFail("不是用量服务端时应当报错")
        } catch {
            XCTAssertEqual(error as? UsageSyncError, .invalidResponse)
        }
    }

    // MARK: 真实服务端（可选）

    /// 对着真正运行的服务端走一遍上传和读取。需要设置环境变量，否则跳过：
    /// `LOCKGATE_USAGE_TEST_SERVER=http://127.0.0.1:8787 LOCKGATE_USAGE_TEST_TOKEN=… swift test --filter UsageSyncTests`
    func testAgainstARunningServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["LOCKGATE_USAGE_TEST_SERVER"], let token = environment["LOCKGATE_USAGE_TEST_TOKEN"] else {
            throw XCTSkip("未设置 LOCKGATE_USAGE_TEST_SERVER / LOCKGATE_USAGE_TEST_TOKEN")
        }
        let client = UsageSyncClient(server: try XCTUnwrap(UsageSyncServer(address: address, token: token)))
        try await client.ping()
        let device = "test-\(UUID().uuidString.lowercased())"
        let days = ledger([sample(day: 15), sample(day: 16, agent: .codex, model: "gpt-6.2-sol")])
            .syncDays(includeProjects: true, timeZone: calendar.timeZone)
        let first = try await client.push(device: device, name: "集成测试", days: days)
        XCTAssertEqual(first, 2)
        let second = try await client.push(device: device, name: "集成测试", days: days)
        XCTAssertEqual(second, 0)

        let everything = try await client.usage()
        let stored = try XCTUnwrap(everything.devices.first { $0.id == device })
        XCTAssertEqual(stored.name, "集成测试")
        XCTAssertNotNil(stored.updated)
        XCTAssertEqual(stored.days["2026-12-15"], days["2026-12-15"]?.rows)
        let recent = try await client.usage(since: "2026-12-16").devices.first { $0.id == device }
        XCTAssertEqual(recent?.days.keys.sorted(), ["2026-12-16"])

        try await client.deleteDevice(device)
        let remaining = try await client.usage().devices
        XCTAssertFalse(remaining.contains { $0.id == device })
    }
}

final class ProbeDomainMergeTests: XCTestCase {
    func testMergeReportsAddedDuplicateAndInvalidEntries() {
        let existing = ["claude.ai"]
        let clean = ProbeDomain.merge("anthropic.com, https://claude.com/x", into: existing)
        XCTAssertEqual(clean.added, ["anthropic.com", "claude.com"])
        XCTAssertNil(clean.message)

        let mixed = ProbeDomain.merge("claude.ai anthropic.com 8.8.8.8", into: existing)
        XCTAssertEqual(mixed.added, ["anthropic.com"])
        XCTAssertEqual(mixed.invalid, ["8.8.8.8"])
        XCTAssertEqual(mixed.message, "已添加 1 个；1 个已在列表中；1 个格式无效：8.8.8.8。")

        XCTAssertEqual(ProbeDomain.merge("claude.ai", into: existing).message, "1 个已在列表中。")
        XCTAssertEqual(ProbeDomain.merge("  ", into: existing).message, "没有可添加的域名。")
    }
}
