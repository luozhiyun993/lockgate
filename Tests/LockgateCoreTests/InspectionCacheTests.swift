import XCTest
@testable import LockgateCore

final class InspectionCacheTests: XCTestCase {
    private var root: URL!
    private var clock: TimeInterval = 1_000

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lockgate-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: InstallationDiscovery.canonical(directory.path), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeCache() -> InspectionCache {
        InspectionCache(lifetime: 30, now: { [unowned self] in self.clock })
    }

    @discardableResult
    private func write(_ path: String, _ data: Data = Data("x".utf8), executable: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
        return url
    }

    /// 在 `name` 处建立一个带指定标识的应用包，返回其主程序路径。
    private func makeBundle(_ name: String, identifier: String) throws -> URL {
        let executable = try write("\(name)/Contents/MacOS/Main", Data("#!/bin/sh\nexit 0\n".utf8), executable: true)
        let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Main", "CFBundlePackageType": "APPL"]
        try write("\(name)/Contents/Info.plist", PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
        return executable
    }

    func testCanonicalPathIsReusedUntilLifetimeExpires() throws {
        let first = try write("first")
        let second = try write("second")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        let cache = makeCache()
        XCTAssertEqual(cache.canonical(link.path), first.path)

        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
        clock += 29
        XCTAssertEqual(cache.canonical(link.path), first.path, "within the lifetime the earlier answer is reused")
        clock += 2
        XCTAssertEqual(cache.canonical(link.path), second.path, "after the lifetime the path is resolved again")
    }

    func testResetAndClockRollbackDropCachedAnswers() throws {
        let first = try write("first")
        let second = try write("second")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        let cache = makeCache()
        XCTAssertEqual(cache.canonical(link.path), first.path)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)

        clock -= 5
        XCTAssertEqual(cache.canonical(link.path), second.path, "an answer stamped in the future is not trusted")
        XCTAssertGreaterThan(InspectionCache.monotonicNow(), 0)

        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
        cache.reset()
        XCTAssertEqual(cache.canonical(link.path), first.path)
    }

    func testDesktopMembershipIsReusedUntilLifetimeExpires() throws {
        let executable = try makeBundle("Desktop.app", identifier: InstallationDiscovery.desktopBundleIdentifier)
        let bundle = root.appendingPathComponent("Desktop.app")
        let cache = makeCache()
        XCTAssertEqual(cache.desktopApplication(containingExecutable: executable.path)?.path, bundle.path)

        try FileManager.default.removeItem(at: bundle)
        XCTAssertNil(InstallationDiscovery.desktopApplication(containingExecutable: executable.path))
        XCTAssertEqual(cache.desktopApplication(containingExecutable: executable.path)?.path, bundle.path)
        clock += 31
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path))
    }

    func testUndeterminedDesktopAnswerIsNotCached() throws {
        // 应用包还不存在（例如正在安装）：此时的「不属于」不确定，不能缓存。
        let executable = root.appendingPathComponent("Pending.app/Contents/MacOS/Main")
        let cache = makeCache()
        XCTAssertFalse(InstallationDiscovery.desktopMembership(containingExecutable: executable.path).definitive)
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path))

        _ = try makeBundle("Pending.app", identifier: InstallationDiscovery.desktopBundleIdentifier)
        XCTAssertEqual(cache.desktopApplication(containingExecutable: executable.path)?.path,
                       root.appendingPathComponent("Pending.app").path,
                       "the bundle must be recognised on the very next check")
    }

    func testBundleThatGainsItsIdentifierIsRecognisedOnTheNextCheck() throws {
        // 安装到一半：应用包目录和主程序已在，Info.plist 还没有标识。
        let executable = try write("Half.app/Contents/MacOS/Main", Data("#!/bin/sh\nexit 0\n".utf8), executable: true)
        try write("Half.app/Contents/Info.plist",
                  PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Main"], format: .xml, options: 0))
        let cache = makeCache()
        XCTAssertFalse(InstallationDiscovery.desktopMembership(containingExecutable: executable.path).definitive)
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path))

        _ = try makeBundle("Half.app", identifier: InstallationDiscovery.desktopBundleIdentifier)
        XCTAssertEqual(cache.desktopApplication(containingExecutable: executable.path)?.path,
                       root.appendingPathComponent("Half.app").path)
    }

    func testBundleReplacedInPlaceIsReevaluated() throws {
        let executable = try makeBundle("Swap.app", identifier: "com.example.other")
        let bundle = root.appendingPathComponent("Swap.app")
        let cache = makeCache()
        XCTAssertNil(InstallationDiscovery.desktopApplication(containingExecutable: executable.path))
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path))

        // 同一路径换成 Claude Desktop：不带缓存的判定立即识别，带缓存的在有效期过后识别。
        _ = try makeBundle("Swap.app", identifier: InstallationDiscovery.desktopBundleIdentifier)
        XCTAssertEqual(InstallationDiscovery.desktopApplication(containingExecutable: executable.path)?.path, bundle.path)
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path), "a definitive answer is kept for the lifetime")
        clock += 31
        XCTAssertEqual(cache.desktopApplication(containingExecutable: executable.path)?.path, bundle.path)

        // 反过来换回别的应用：不再被当作 Claude Desktop。
        _ = try makeBundle("Swap.app", identifier: "com.example.other")
        XCTAssertNil(InstallationDiscovery.desktopApplication(containingExecutable: executable.path))
        cache.reset()
        XCTAssertNil(cache.desktopApplication(containingExecutable: executable.path))
    }

    func testOtherApplicationsAndPlainPathsAreDefinitivelyNotDesktop() throws {
        let other = try makeBundle("Other.app", identifier: "com.example.other")
        let plain = try write("bin/tool", executable: true)
        for path in [other.path, plain.path] {
            let membership = InstallationDiscovery.desktopMembership(containingExecutable: path)
            XCTAssertNil(membership.application)
            XCTAssertTrue(membership.definitive, path)
        }
    }

    func testInstallationScanIsReusedUntilLifetimeExpiresOrNewExecutableAppears() {
        let cache = makeCache()
        var scans = 0
        let scan: (LockgateSettings) -> ClaudeInstallations = { _ in
            scans += 1
            return ClaudeInstallations(nativeExecutables: ["/scan/\(scans)"])
        }
        let settings = LockgateSettings()
        cache.observe(executables: ["/usr/bin/a", "/usr/bin/b"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/1"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/1"])

        cache.observe(executables: ["/usr/bin/a"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/1"],
                       "executables that were already running do not force a new scan")

        cache.observe(executables: ["/usr/bin/a", "/new/claude"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/2"],
                       "an executable that was not running at the previous check forces a new scan")

        // 运行过的路径退出后再次出现（例如删除后重新安装）：同样要重新扫描。
        cache.observe(executables: ["/usr/bin/a", "/new/claude"])
        cache.observe(executables: ["/new/claude"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/2"])
        cache.observe(executables: ["/usr/bin/a", "/new/claude"])
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/3"],
                       "an executable that stopped and came back forces a new scan")

        clock += 31
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/4"])

        cache.reset()
        XCTAssertEqual(cache.installedLocations(settings: settings, scan: scan).nativeExecutables, ["/scan/5"])
        XCTAssertEqual(scans, 5)
    }

    func testInstallationScanIsKeptPerInstallPathSettings() {
        let cache = makeCache()
        var scanned: [String] = []
        let scan: (LockgateSettings) -> ClaudeInstallations = { settings in
            scanned.append(settings.cliExecutablePath)
            return ClaudeInstallations()
        }
        var custom = LockgateSettings()
        custom.cliExecutablePath = "/opt/tools/claude"
        var otherRules = LockgateSettings()
        otherRules.country = "US"
        for settings in [LockgateSettings(), custom, LockgateSettings(), custom, otherRules] {
            _ = cache.installedLocations(settings: settings, scan: scan)
        }
        XCTAssertEqual(scanned, ["", "/opt/tools/claude"], "only the install paths decide which scan applies")
    }

    func testScanStartedBeforeInvalidationIsNotStored() {
        let cache = makeCache()
        var scans = 0
        let settings = LockgateSettings()
        // 扫描进行期间出现了新的可执行路径：这次扫描的结果可能已经过时，不能写回缓存。
        _ = cache.installedLocations(settings: settings) { _ in
            scans += 1
            cache.observe(executables: ["/new/claude"])
            return ClaudeInstallations()
        }
        _ = cache.installedLocations(settings: settings) { _ in
            scans += 1
            cache.reset()
            return ClaudeInstallations()
        }
        _ = cache.installedLocations(settings: settings) { _ in
            scans += 1
            return ClaudeInstallations()
        }
        _ = cache.installedLocations(settings: settings) { _ in
            scans += 1
            return ClaudeInstallations()
        }
        XCTAssertEqual(scans, 3, "scans overtaken by an invalidation or a reset are discarded; the next one is kept")
    }

    func testCachedInspectionMatchesUncachedDiscovery() throws {
        let executable = try makeBundle("Desktop.app", identifier: InstallationDiscovery.desktopBundleIdentifier)
        let helper = try write("Desktop.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper", executable: true)
        let other = try makeBundle("Other.app", identifier: "com.example.other")
        let uid = getuid()
        let processes = [executable.path, helper.path, other.path, "/usr/bin/true"].enumerated().map { index, path in
            ProcessIdentity(pid: Int32(90_000 + index), uid: uid, started: "1.000000", executable: path)
        }
        let settings = LockgateSettings()
        let cache = makeCache()
        for _ in 0..<2 {
            let cached = cache.installations(settings: settings, processes: processes)
            let direct = InstallationDiscovery.discover(settings: settings, processes: processes)
            XCTAssertEqual(cached.desktopApplications, direct.desktopApplications)
            XCTAssertEqual(cached.cliCommands, direct.cliCommands)
            XCTAssertEqual(cached.nativeExecutables, direct.nativeExecutables)
            XCTAssertEqual(cached.scriptEntrypoints, direct.scriptEntrypoints)
            XCTAssertTrue(cached.desktopApplications.contains(root.appendingPathComponent("Desktop.app")))

            let viaCache = ProcessInspector.evaluate(processes, settings: settings, uid: uid, installations: cached,
                                                     arguments: { _ in [] }, lifecycle: { _ in .running },
                                                     canonical: cache.canonical)
            let plain = ProcessInspector.evaluate(processes, settings: settings, uid: uid, installations: direct,
                                                  arguments: { _ in [] }, lifecycle: { _ in .running })
            XCTAssertEqual(viaCache.targets, plain.targets)
            XCTAssertEqual(viaCache.targets.map(\.executable), [executable.path, helper.path])
        }
    }
}
