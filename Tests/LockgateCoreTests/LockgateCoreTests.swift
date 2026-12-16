import XCTest
@testable import LockgateCore
import Darwin

final class LockgatePolicyTests: XCTestCase {
    private let healthy = LocalHealth.healthy(interface: "utun1500")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func exit(_ ip: String = "8.8.8.8", _ country: String = "JP") -> ExitHealth {
        .known(ExitObservation(ip: ip, country: country, timestamp: now))
    }

    func testMatchingCountryAllowsLaunchAndIPChangeOnlyWarns() {
        let settings = LockgateSettings()
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exit: exit(), now: now), .allow)
        let changed = LockgatePolicy.evaluate(settings: settings, local: healthy, exit: exit(), previousIP: "1.1.1.1", now: now)
        guard case .warn = changed else { return XCTFail("Same-country changes must only warn") }
        XCTAssertTrue(changed.mayLaunch)
    }

    // MARK: 多个参考域名

    private func exits(_ checks: (String, ExitHealth)...) -> ExitStatus {
        ExitStatus(checks: checks.map { ExitCheck(host: $0.0, health: $0.1) })
    }

    func testEveryReferenceHostMustMatchTheTargetCountry() {
        let settings = LockgateSettings()
        let same = exits(("api.anthropic.com", exit()), ("claude.ai", exit()))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: same, now: now), .allow)

        // 分流规则把 claude.ai 送去了别的地区：第一个域名正常也要急停，并写明是哪个域名。
        let split = exits(("api.anthropic.com", exit()), ("claude.ai", exit("9.9.9.9", "HK")))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: split, now: now),
                       .trip("访问 claude.ai 的出口地区为 HK，目标地区为 JP。"))

        // 所有域名走同一个出口时，原因保持原来的写法。
        let wrong = exits(("api.anthropic.com", exit("8.8.8.8", "US")), ("claude.ai", exit("8.8.8.8", "US")))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: wrong, now: now),
                       .trip("出口地区为 US，目标地区为 JP。"))
    }

    func testDifferentExitsInTheTargetCountryAreAllowedUnlessPinned() {
        var settings = LockgateSettings()
        let split = exits(("api.anthropic.com", exit("8.8.8.8")), ("claude.ai", exit("9.9.9.9")))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: split, now: now), .allow)
        // 「出口 IP 是否变化」只跟第一个域名的出口比。
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: split, previousIP: "8.8.8.8", now: now), .allow)

        settings.pinEnabled = true
        settings.pinnedIP = "8.8.8.8"
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: split, now: now),
                       .trip("访问 claude.ai 的出口 IP 与手动指定的地址不一致。"))
    }

    func testUnreachableReferenceHostWaitsButDoesNotHideAMismatchElsewhere() {
        let settings = LockgateSettings()
        let timeout = ExitHealth.unknown("访问 claude.ai 时网络不通或出口检测超时；继续检测，不急停。")

        // 一个域名没测到、另一个正常：不急停，但门禁不放行。
        let partial = exits(("api.anthropic.com", exit()), ("claude.ai", timeout))
        let waiting = LockgatePolicy.evaluate(settings: settings, local: healthy, exits: partial, now: now)
        XCTAssertEqual(waiting, .wait("访问 claude.ai 时网络不通或出口检测超时；继续检测，不急停。"))
        XCTAssertFalse(waiting.mayLaunch)

        // 一个域名没测到、另一个测到的地区不符：照样急停，并写明是哪个域名（不能读成整体出口不符）。
        let apiTimeout = ExitHealth.unknown("访问 api.anthropic.com 时网络不通或出口检测超时；继续检测，不急停。")
        let leaking = exits(("api.anthropic.com", apiTimeout), ("claude.ai", exit("9.9.9.9", "CN")))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: leaking, now: now),
                       .trip("访问 claude.ai 的出口地区为 CN，目标地区为 JP。"))

        // 指定出口 IP 同理。
        var pinned = settings
        pinned.pinEnabled = true
        pinned.pinnedIP = "8.8.8.8"
        XCTAssertEqual(LockgatePolicy.evaluate(settings: pinned, local: healthy,
                                               exits: exits(("api.anthropic.com", apiTimeout), ("claude.ai", exit("9.9.9.9"))), now: now),
                       .trip("访问 claude.ai 的出口 IP 与手动指定的地址不一致。"))

        // 还没有任何结果。
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: .unknown("正在检测出口…"), now: now),
                       .wait("正在检测出口…"))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy, exits: ExitStatus(checks: []), now: now),
                       .wait("等待出口检测。"))
    }

    /// iOS 版用 `ExitRule.verdict` 判定，Mac 的门禁用 `LockgatePolicy.evaluate`：同样的出口必须得出同样的结论和原因。
    func testSharedExitVerdictAgreesWithTheGate() {
        let hosts = ["api.anthropic.com", "claude.ai"]
        let cases: [(name: String, first: (String, String)?, second: (String, String)?, pin: String?)] = [
            ("全部符合", ("8.8.8.8", "JP"), ("8.8.8.8", "JP"), nil),
            ("同地区不同节点", ("8.8.8.8", "JP"), ("9.9.9.9", "JP"), nil),
            ("同地区不同节点且指定了 IP", ("8.8.8.8", "JP"), ("9.9.9.9", "JP"), "8.8.8.8"),
            ("第二个域名地区不符", ("8.8.8.8", "JP"), ("9.9.9.9", "HK"), nil),
            ("整体地区不符", ("8.8.8.8", "US"), ("8.8.8.8", "US"), nil),
            ("IP 和地区都不符时先报 IP", ("9.9.9.9", "US"), ("9.9.9.9", "US"), "8.8.8.8"),
            ("IP 一致但地区不符", ("8.8.8.8", "US"), ("8.8.8.8", "US"), "8.8.8.8"),
            ("指定的是 IPv4、出口是 IPv6", ("2606:4700::1111", "JP"), ("2606:4700::1111", "JP"), "8.8.8.8"),
            ("一个没测到、另一个符合", ("8.8.8.8", "JP"), nil, nil),
            ("一个没测到、另一个地区不符", nil, ("9.9.9.9", "CN"), nil),
            ("一个没测到、另一个 IP 不符", nil, ("9.9.9.9", "JP"), "8.8.8.8"),
            ("都没测到", nil, nil, nil),
        ]
        for item in cases {
            var settings = LockgateSettings()
            if let pin = item.pin {
                settings.pinEnabled = true
                settings.pinnedIP = pin
            }
            let found = [item.first, item.second]
            let status = ExitStatus(checks: zip(hosts, found).map { host, exit in
                ExitCheck(host: host, health: exit.map { self.exit($0.0, $0.1) } ?? .unknown("访问 \(host) 时网络不通或出口检测超时；继续检测，不急停。"))
            })
            let gate = LockgatePolicy.evaluate(settings: settings, local: healthy, exits: status, now: now)
            let verdict = ExitRule.verdict(hosts: hosts, observed: status.observed.map { (host: $0.host, observation: $0.observation) },
                                           country: settings.country, pinnedIP: item.pin)
            switch (gate, verdict) {
            case (.allow, .pass), (.wait, .incomplete): break
            case (.trip(let reason), .violation(let same)): XCTAssertEqual(reason, same, item.name)
            default: XCTFail("\(item.name)：门禁是 \(gate)，共用判定是 \(verdict)")
            }
        }
    }

    func testStaleObservationOnAnyReferenceHostCannotLaunchOrTrip() {
        let settings = LockgateSettings()
        let old = ExitHealth.known(ExitObservation(ip: "9.9.9.9", country: "US", timestamp: now.addingTimeInterval(-26)))
        // 过期的结果不作数：即使它不符合规则也只等待重新检测，不急停。
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy,
                                               exits: exits(("api.anthropic.com", exit()), ("claude.ai", old)), now: now),
                       .wait("出口信息已过期，等待重新检测。"))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy,
                                               exits: exits(("api.anthropic.com", old), ("claude.ai", exit())), now: now),
                       .wait("出口信息已过期，等待重新检测。"))
    }

    func testWrongCountryTrips() {
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy, exit: exit("8.8.8.8", "US"), now: now)
        guard case .trip = result else { return XCTFail("Country mismatch must trip") }
        XCTAssertFalse(result.mayLaunch)
    }

    func testPinnedMismatchTripsWithinSameCountry() {
        var settings = LockgateSettings()
        settings.pinEnabled = true
        settings.pinnedIP = "1.1.1.1"
        guard case .trip = LockgatePolicy.evaluate(settings: settings, local: healthy, exit: exit(), now: now) else {
            return XCTFail("Pinned IP must match even within target country")
        }
    }

    func testPinnedMatchDoesNotOverrideWrongCountry() {
        var settings = LockgateSettings()
        settings.pinEnabled = true
        settings.pinnedIP = "8.8.8.8"
        guard case .trip = LockgatePolicy.evaluate(settings: settings, local: healthy, exit: exit("8.8.8.8", "US"), now: now) else {
            return XCTFail("Pinning adds a constraint; it does not bypass country checks")
        }
    }

    func testTimeoutDoesNotTripButBlocksLaunch() {
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy, exit: .unknown("timeout"), now: now)
        XCTAssertEqual(result, .wait("timeout"))
        var state = ProtectionState()
        state.enabled = true
        state.observe(result)
        XCTAssertNil(state.lockedReason)
        XCTAssertFalse(result.mayLaunch)
    }

    func testConfirmedKernelFailureTripsEvenWhenNetworkIsUnknown() {
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: .unsafe("kernel stopped"), exit: .unknown("timeout"), now: now)
        XCTAssertEqual(result, .trip("kernel stopped"))
    }

    func testUnknownLocalDoesNotHideConfirmedExitMismatch() {
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: .unknown("route unavailable"), exit: exit("8.8.8.8", "US"), now: now)
        guard case .trip = result else { return XCTFail("Confirmed exit violation must trip") }
    }

    func testUnknownProcessesBlockLaunchWithoutChangingHealthyNetwork() {
        let processes = ProcessHealth(targets: nil)
        XCTAssertNil(processes.count)
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
            exit: exit(), processes: processes, now: now)
        XCTAssertEqual(result, .wait(processes.summary))
        XCTAssertEqual(healthy.summary, "网络路径已确认 · utun1500")
        XCTAssertEqual(LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
            exit: exit(), now: now), .allow)
        var state = ProtectionState()
        state.enabled = true
        state.heartbeat = now
        state.observe(result)
        XCTAssertNil(state.lockedReason)
        XCTAssertFalse(state.permitsLaunch(result, now: now))
        state.lockedReason = "existing lock"
        XCTAssertFalse(state.recover(result))
        XCTAssertEqual(state.lockedReason, "existing lock")
    }

    func testZeroProcessesAreSuccessfulInspectionNotUnknown() {
        let processes = ProcessHealth(targets: [])
        XCTAssertEqual(processes, .healthy(count: 0))
        XCTAssertEqual(processes.count, 0)
        XCTAssertEqual(processes.summary, "进程检查已完成 · 已识别 0 个受保护进程")
        XCTAssertEqual(LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
            exit: exit(), processes: processes, now: now), .allow)
        let target = ProcessIdentity(pid: 100, uid: 501, started: "today", executable: "/bin/sleep")
        XCTAssertEqual(ProcessHealth(targets: [target]), .healthy(count: 1))
    }

    func testUnknownProcessesDoNotHideConfirmedNetworkOrExitFaults() {
        let processes = ProcessHealth(targets: nil)
        XCTAssertEqual(LockgatePolicy.evaluate(settings: LockgateSettings(), local: .unsafe("proxy refused"),
            exit: .unknown("timeout"), processes: processes, now: now), .trip("proxy refused"))
        guard case .trip = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
            exit: exit("8.8.8.8", "US"), processes: processes, now: now) else {
            return XCTFail("Unknown processes must not hide a confirmed country mismatch")
        }
        var settings = LockgateSettings()
        settings.pinEnabled = true
        settings.pinnedIP = "1.1.1.1"
        guard case .trip = LockgatePolicy.evaluate(settings: settings, local: healthy,
            exit: exit(), processes: processes, now: now) else {
            return XCTFail("Unknown processes must not hide a confirmed IP mismatch")
        }
    }

    func testSeparateProcessStatusPreservesLegacyGateDecisions() {
        var pinned = LockgateSettings()
        pinned.pinEnabled = true
        pinned.pinnedIP = "1.1.1.1"
        let staleExit = ExitHealth.known(ExitObservation(ip: "8.8.8.8", country: "JP",
            timestamp: now.addingTimeInterval(-26)))
        for settings in [LockgateSettings(), pinned] {
            for local in [healthy, .unknown("route unavailable"), .unsafe("proxy refused")] {
                for observation in [exit(), exit("8.8.8.8", "US"), .unknown("timeout"), staleExit] {
                    for processes in [ProcessHealth.healthy(count: 0), ProcessHealth(targets: nil)] {
                        var legacyLocal = local
                        if case .healthy = local, case .unknown(let reason) = processes {
                            legacyLocal = .unknown(reason)
                        }
                        let legacy = LockgatePolicy.evaluate(settings: settings, local: legacyLocal,
                            exit: observation, previousIP: "1.1.1.1", now: now)
                        let separated = LockgatePolicy.evaluate(settings: settings, local: local,
                            exit: observation, processes: processes, previousIP: "1.1.1.1", now: now)
                        XCTAssertEqual(separated, legacy)
                    }
                }
            }
        }
    }

    func testPartialProcessesBlockLaunchButKeepVerifiedCountAndNetworkFaultPriority() {
        let processes = ProcessHealth.partial(count: 2, reason: "Claude candidate unresolved")
        XCTAssertEqual(processes.count, 2)
        let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
            exit: exit(), processes: processes, now: now)
        XCTAssertEqual(result, .wait("Claude candidate unresolved"))
        XCTAssertEqual(LockgatePolicy.evaluate(settings: LockgateSettings(), local: .unsafe("proxy refused"),
            exit: exit(), processes: processes, now: now), .trip("proxy refused"))
    }

    func testStaleOrFutureObservationCannotLaunch() {
        for timestamp in [now.addingTimeInterval(-26), now.addingTimeInterval(10)] {
            let result = LockgatePolicy.evaluate(settings: LockgateSettings(), local: healthy,
                exit: .known(ExitObservation(ip: "8.8.8.8", country: "JP", timestamp: timestamp)), now: now)
            guard case .wait = result else { return XCTFail("Unusable observations cannot authorize launch") }
        }
    }

    func testObservationModeDoesNotLockOrAllowLaunch() {
        var state = ProtectionState()
        state.heartbeat = now
        state.observe(.trip("wrong country"))
        XCTAssertNil(state.lockedReason)
        XCTAssertFalse(state.permitsLaunch(.allow, now: now))
    }

    func testRecoveryRequiresManualSuccessfulCheckAndEnabledProtection() {
        var state = ProtectionState()
        state.enabled = true
        state.heartbeat = now
        state.observe(.trip("wrong country"))
        state.observe(.allow)
        XCTAssertEqual(state.lockedReason, "wrong country")
        XCTAssertFalse(state.permitsLaunch(.allow, now: now))
        XCTAssertFalse(state.recover(.wait("timeout")))
        state.enabled = false
        XCTAssertFalse(state.recover(.allow))
        state.enabled = true
        XCTAssertTrue(state.recover(.allow))
        XCTAssertTrue(state.permitsLaunch(.allow, now: now))
        XCTAssertFalse(state.permitsLaunch(.allow, now: now.addingTimeInterval(9)))
    }

    func testIPv6CanonicalEquality() {
        var settings = LockgateSettings()
        settings.pinEnabled = true
        settings.pinnedIP = "2606:4700:4700:0000:0000:0000:0000:1111"
        XCTAssertEqual(LockgatePolicy.evaluate(settings: settings, local: healthy,
            exit: exit("2606:4700:4700::1111"), now: now), .allow)
    }

    func testTraceRejectsMalformedDuplicateAndUnknownData() {
        for text in ["<html>blocked</html>", "ip=8.8.8.8\nloc=XX", "ip=127.0.0.1\nloc=JP",
                     "ip=8.8.8.8\nloc=JP\nloc=US", "ip=abc\nloc=JP", "ip=8.8.8.8"] {
            XCTAssertNil(ExitObservation.parse(text))
        }
        XCTAssertEqual(ExitObservation.parse("fl=test\nip=8.8.8.8\nloc=JP\n", now: now)?.country, "JP")
    }

    func testCustomStopTargetsMatchBundleAndExactExecutableOnly() {
        let uid = getuid()
        func process(_ pid: Int32, _ path: String, uid: UInt32 = uid, verified: Bool = true) -> ProcessIdentity {
            ProcessIdentity(pid: pid, uid: uid, started: "1.000000", executable: path, executableVerified: verified)
        }
        let processes = [
            process(90001, "/Applications/Demo.app/Contents/MacOS/Demo"),
            process(90002, "/Applications/Demo.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            process(90003, "/Applications/Demo.app.backup/Contents/MacOS/Demo"),
            process(90004, "/Applications/Demo2.app/Contents/MacOS/Demo2"),
            process(90005, "/opt/tools/bin/agent"),
            process(90006, "/opt/tools/bin/agent-helper"),
            process(90007, "/Applications/Demo.app/Contents/MacOS/Demo", uid: uid &+ 1),
            process(90008, "Demo", verified: false),
            process(getpid(), "/Applications/Demo.app/Contents/MacOS/Self")
        ]
        let entries = [" /Applications/Demo.app ", "/opt/tools/bin/agent", "", "/Applications/Demo.app"]
        XCTAssertEqual(CustomStopTargets.normalized(entries), ["/Applications/Demo.app", "/opt/tools/bin/agent"])
        XCTAssertEqual(CustomStopTargets.targets(in: processes, entries: entries).map(\.pid), [90001, 90002, 90005])
        XCTAssertTrue(CustomStopTargets.targets(in: processes, entries: []).isEmpty)
        XCTAssertTrue(CustomStopTargets.targets(in: processes, entries: ["Demo", "/"]).isEmpty)
    }

    func testCustomStopSettingsValidateAndLoadFromOldState() throws {
        var settings = LockgateSettings()
        settings.customStopApplications = ["/Applications/Demo.app", "~/Applications/Other.app"]
        XCTAssertNil(settings.validationError)
        let decoded = try JSONDecoder().decode(LockgateSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        settings.customStopApplications = ["Demo.app"]
        XCTAssertNotNil(settings.validationError)
        settings.customStopApplications = (0...CustomStopTargets.limit).map { "/Applications/App\($0).app" }
        XCTAssertNotNil(settings.validationError)
        let old = Data(#"{"country":"JP","pinnedIP":"","pinEnabled":false,"protectDesktop":true,"protectCLI":true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(LockgateSettings.self, from: old).customStopApplications, [])
    }

    func testInvalidSettingsBlock() {
        var settings = LockgateSettings()
        settings.country = "Japan"
        XCTAssertNotNil(settings.validationError)
        settings.country = "JP"
        settings.pinEnabled = true
        for value in ["", "127.0.0.1", "198.18.0.1", "10.0.0.1", "1.1.1.1:7890", "::1"] {
            settings.pinnedIP = value
            XCTAssertNotNil(settings.validationError)
        }
    }

    func testLockAndSettingsPersistAcrossRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StateStore(directory: directory)
        var state = ProtectionState()
        state.enabled = true
        state.settings.pinEnabled = true
        state.settings.pinnedIP = "1.1.1.1"
        state.observe(.trip("pinned mismatch"))
        try store.save(state)
        let restored = try store.load()
        XCTAssertEqual(restored.lockedReason, "pinned mismatch")
        XCTAssertEqual(restored.settings, state.settings)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
}

final class InspectionTests: XCTestCase {
    func testInstallationDiscoveryAcrossCustomLayouts() throws {
        XCTAssertGreaterThan(try discoveryRegressionChecks(), 25)
    }

    func testRouteParserReadsActualInterface() {
        XCTAssertEqual(LocalInspector.routeInterface(from: "gateway: 10.0.0.1\n  interface: utun7\n"), "utun7")
        XCTAssertNil(LocalInspector.routeInterface(from: "route: not in table"))
    }

    func testProcessSnapshotDoesNotDependOnLocaleOrTimeZone() throws {
        // 曾经解析 ps 的 lstart 文本：zh_TW 等区域设置下字段数不同，所有进程行解析失败、识别数恒为 0。
        let saved = ["LANG", "LC_ALL", "TZ"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        defer {
            for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
            tzset()
        }
        func parent() throws -> ProcessIdentity {
            try XCTUnwrap(ProcessInspector.snapshot()?.first { $0.pid == getppid() })
        }
        setenv("LANG", "zh_TW.UTF-8", 1); setenv("LC_ALL", "zh_TW.UTF-8", 1); setenv("TZ", "Asia/Taipei", 1); tzset()
        let first = try parent()
        setenv("LANG", "ar_SA.UTF-8", 1); setenv("LC_ALL", "ar_SA.UTF-8", 1); setenv("TZ", "America/Los_Angeles", 1); tzset()
        XCTAssertEqual(try parent(), first)
        XCTAssertNotNil(first.started.range(of: #"^[0-9]+\.[0-9]{6}$"#, options: .regularExpression))
    }

    func testStartIdentityKeepsMicrosecondPrecision() {
        XCTAssertEqual(ProcessInspector.startIdentity(seconds: 1_795_000_000, microseconds: 42), "1795000000.000042")
        XCTAssertNotEqual(ProcessInspector.startIdentity(seconds: 1, microseconds: 10),
                          ProcessInspector.startIdentity(seconds: 1, microseconds: 100))
    }

    func testNativeCLIWithShortProcessTitleUsesKernelPath() throws {
        let raw = ProcessIdentity(pid: 94272, uid: 501, started: "1.000000", executable: "claude", executableVerified: false)
        let installed = "/Users/example/.local/share/claude/versions/2.1.319"
        XCTAssertFalse(raw.executableVerified)
        let resolved = raw.resolvingExecutable(installed)
        XCTAssertEqual(resolved.pid, raw.pid)
        XCTAssertEqual(resolved.started, raw.started)
        XCTAssertTrue(ProcessInspector.isProtected(resolved, settings: LockgateSettings(), uid: 501, cliExecutable: installed))
        var settings = LockgateSettings()
        settings.protectCLI = false
        XCTAssertFalse(ProcessInspector.isProtected(resolved, settings: settings, uid: 501, cliExecutable: installed))
    }

    func testMisleadingProcessTitleCannotAuthorizeTermination() throws {
        let installed = "/Users/example/.local/share/claude/versions/2.1.319"
        let raw = ProcessIdentity(pid: 94272, uid: 501, started: "1.000000", executable: installed, executableVerified: false)
        XCTAssertFalse(ProcessInspector.isProtected(raw, settings: LockgateSettings(), uid: 501, cliExecutable: installed))
        let resolved = raw.resolvingExecutable("/bin/sleep")
        XCTAssertFalse(ProcessInspector.isProtected(resolved, settings: LockgateSettings(), uid: 501, cliExecutable: installed))
    }

    func testUnresolvedCandidateIsUnknownInsteadOfZeroTargets() throws {
        let raw = ProcessIdentity(pid: 94272, uid: 501, started: "1.000000", executable: "claude", executableVerified: false)
        XCTAssertTrue(ProcessInspector.hasUnresolvedCandidate(raw.resolvingExecutable(nil), settings: LockgateSettings(), uid: 501))
        XCTAssertTrue(ProcessInspector.hasUnresolvedCandidate(raw.resolvingExecutable("claude"), settings: LockgateSettings(), uid: 501))
        XCTAssertFalse(ProcessInspector.hasUnresolvedCandidate(raw, settings: LockgateSettings(), uid: 502))
        XCTAssertFalse(ProcessInspector.hasUnresolvedCandidate(raw.resolvingExecutable("/bin/sleep"), settings: LockgateSettings(), uid: 501))
    }

    func testDesktopMainAndHelperPathsRemainRecognized() throws {
        for path in ["/Applications/Claude.app/Contents/MacOS/Claude",
                     "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"] {
            let raw = ProcessIdentity(pid: 94272, uid: 501, started: "1.000000", executable: "Claude", executableVerified: false)
            XCTAssertTrue(ProcessInspector.isProtected(raw.resolvingExecutable(path), settings: LockgateSettings(), uid: 501,
                installations: ClaudeInstallations(desktopApplications: [URL(fileURLWithPath: "/Applications/Claude.app")])) )
        }
    }

    func testMatcherDoesNotSelectOtherUsersOrSimilarNames() {
        let settings = LockgateSettings()
        func process(_ path: String, uid: UInt32 = 501) -> ProcessIdentity {
            ProcessIdentity(pid: 100, uid: uid, started: "today", executable: path)
        }
        let desktopInstallations = ClaudeInstallations(desktopApplications: [URL(fileURLWithPath: "/Applications/Claude.app")])
        XCTAssertTrue(ProcessInspector.isProtected(process("/Applications/Claude.app/Contents/MacOS/Claude"), settings: settings, uid: 501, installations: desktopInstallations))
        XCTAssertFalse(ProcessInspector.isProtected(process("/Applications/Claude.app/Contents/MacOS/Claude", uid: 502), settings: settings, uid: 501))
        XCTAssertFalse(ProcessInspector.isProtected(process("/tmp/Claude.app/Contents/MacOS/Claude"), settings: settings, uid: 501))
        XCTAssertFalse(ProcessInspector.isProtected(process("/Applications/Claude.app.fake/Contents/MacOS/Claude"), settings: settings, uid: 501))
        XCTAssertFalse(ProcessInspector.isProtected(process("/usr/local/bin/claude-helper"), settings: settings, uid: 501, cliExecutable: "/usr/local/bin/claude"))
    }

    func testNodeMatchingRequiresActualEntrypointNotMentionInEval() {
        let path = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        let identity = ProcessIdentity(pid: 100, uid: 501, started: "today", executable: "/opt/homebrew/bin/node")
        XCTAssertTrue(ProcessInspector.isProtected(identity, settings: LockgateSettings(), uid: 501, cliExecutable: path, arguments: ["node", path]))
        XCTAssertFalse(ProcessInspector.isProtected(identity, settings: LockgateSettings(), uid: 501, cliExecutable: path, arguments: ["node", "-e", path]))
    }

    func testRenamedNodeProcessStillRequiresClaudeEntrypoint() throws {
        let path = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        let raw = ProcessIdentity(pid: 94272, uid: 501, started: "1.000000", executable: "claude", executableVerified: false)
        let identity = raw.resolvingExecutable("/opt/homebrew/bin/node")
        XCTAssertTrue(ProcessInspector.isProtected(identity, settings: LockgateSettings(), uid: 501, cliExecutable: path, arguments: ["node", path]))
        XCTAssertFalse(ProcessInspector.isProtected(identity, settings: LockgateSettings(), uid: 501, cliExecutable: path, arguments: ["node", "/tmp/other.js"]))
    }

    func testKernelFallbackUsesExecutablePathNotMutableArgumentZero() {
        var argc: Int32 = 2
        var data = withUnsafeBytes(of: &argc) { Data($0) }
        data.append(Data("/bin/sleep\0\0claude\0test\0".utf8))
        XCTAssertEqual(ProcessInspector.executablePath(fromKernelArguments: data), "/bin/sleep")
        XCTAssertNil(ProcessInspector.executablePath(fromKernelArguments: Data([0, 0, 0])))
        var relative = withUnsafeBytes(of: &argc) { Data($0) }
        relative.append(Data("claude\0".utf8))
        XCTAssertNil(ProcessInspector.executablePath(fromKernelArguments: relative))
        var truncated = withUnsafeBytes(of: &argc) { Data($0) }
        truncated.append(Data("/bin/sleep".utf8))
        XCTAssertNil(ProcessInspector.executablePath(fromKernelArguments: truncated))
    }

    func testUnrelatedNodeAndSimilarNamesDoNotBlockInspection() {
        let settings = LockgateSettings()
        let cli = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        for name in ["node", "bun", "claude-helper", "/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node",
                     "/Applications/Codex.app/Contents/Resources/cua_node/bin/node"] {
            let identity = ProcessIdentity(pid: 100, uid: 501, started: "today", executable: name, executableVerified: false)
            XCTAssertFalse(ProcessInspector.hasUnresolvedCandidate(identity, settings: settings, uid: 501, cliExecutable: cli))
            let result = ProcessInspector.evaluate([identity], settings: settings, uid: 501, cliExecutable: cli,
                arguments: { _ in ["node", "/tmp/other.js"] }, lifecycle: { _ in XCTFail("Unrelated process must not block"); return .running })
            XCTAssertNil(result.failureReason)
            XCTAssertEqual(result.health, .healthy(count: 0))
        }
    }

    func testExitedCandidatesAreIgnoredButRunningUnknownKeepsVerifiedTargets() {
        let settings = LockgateSettings()
        let target = ProcessIdentity(pid: 100, uid: 501, started: "today", executable: "/Applications/Claude.app/Contents/MacOS/Claude")
        let unknown = ProcessIdentity(pid: 101, uid: 501, started: "today", executable: "claude", executableVerified: false)
        let installations = ClaudeInstallations(desktopApplications: [URL(fileURLWithPath: "/Applications/Claude.app")])
        let exited = ProcessInspector.evaluate([target, unknown], settings: settings, uid: 501, installations: installations,
            arguments: { _ in [] }, lifecycle: { _ in .gone })
        XCTAssertEqual(exited.targets, [target])
        XCTAssertNil(exited.failureReason)
        for lifecycle in [ProcessInspector.ProcessLifecycle.running, .unknown] {
            let partial = ProcessInspector.evaluate([target, unknown], settings: settings, uid: 501, installations: installations,
                arguments: { _ in [] }, lifecycle: { _ in lifecycle })
            XCTAssertEqual(partial.targets, [target])
            XCTAssertNotNil(partial.failureReason)
            XCTAssertEqual(partial.health.count, 1)
            XCTAssertNotNil(partial.health.blockingReason)
        }
    }

    func testOnlyClaudeNodeEntrypointIsTargetOrUnresolvedCandidate() {
        let settings = LockgateSettings()
        let cli = "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"
        let raw = ProcessIdentity(pid: 100, uid: 501, started: "today", executable: "node", executableVerified: false)
        let args = ["node", cli]
        XCTAssertTrue(ProcessInspector.hasUnresolvedCandidate(raw, settings: settings, uid: 501, cliExecutable: cli, arguments: args))
        let unresolved = ProcessInspector.evaluate([raw], settings: settings, uid: 501, cliExecutable: cli,
            arguments: { _ in args }, lifecycle: { _ in .running })
        XCTAssertTrue(unresolved.targets.isEmpty)
        XCTAssertNotNil(unresolved.failureReason)
        let verified = raw.resolvingExecutable("/opt/homebrew/bin/node")
        let result = ProcessInspector.evaluate([verified], settings: settings, uid: 501, cliExecutable: cli,
            arguments: { _ in args }, lifecycle: { _ in .running })
        XCTAssertEqual(result.targets, [verified])
        XCTAssertNil(result.failureReason)
    }

    func testStopperTerminatesOnlyOwnedDisposableChild() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        guard let target = ProcessInspector.snapshot()?.first(where: { $0.pid == child.processIdentifier }) else {
            throw XCTSkip("Process inspection unavailable in this environment")
        }
        XCTAssertTrue(target.executableVerified)
        XCTAssertEqual(target.executable, ProcessInspector.executablePath(pid: child.processIdentifier))
        let unverified = ProcessIdentity(pid: target.pid, uid: target.uid, started: target.started,
                                        executable: target.executable, executableVerified: false)
        let unverifiedReport = await ProcessStopper.stop([unverified])
        XCTAssertEqual(unverifiedReport.stopped, 0)
        XCTAssertTrue(child.isRunning)
        let stale = ProcessIdentity(pid: target.pid, uid: target.uid, started: "different start", executable: target.executable)
        let rejected = await ProcessStopper.stop([stale])
        XCTAssertEqual(rejected.stopped, 0)
        XCTAssertTrue(child.isRunning)
        let report = await ProcessStopper.stop([target])
        child.waitUntilExit()
        XCTAssertEqual(report.stopped, 1)
        XCTAssertEqual(report.failed, 0)
        XCTAssertFalse(child.isRunning)
    }

    func testLegacyDirectoryIsCopiedOnceAndNeverOverwritesNewState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("AgentAccountGuardian")
        let current = root.appendingPathComponent("Lockgate")
        var state = ProtectionState()
        state.enabled = true
        state.observe(.trip("legacy lock"))
        try StateStore(directory: legacy).save(state)

        StateStore.migrateLegacyDirectory(from: legacy, to: current)
        XCTAssertEqual(try StateStore(directory: current).load().lockedReason, "legacy lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))

        var newer = ProtectionState()
        newer.enabled = true
        newer.observe(.trip("newer lock"))
        try StateStore(directory: current).save(newer)
        StateStore.migrateLegacyDirectory(from: legacy, to: current)
        XCTAssertEqual(try StateStore(directory: current).load().lockedReason, "newer lock")
    }
}
