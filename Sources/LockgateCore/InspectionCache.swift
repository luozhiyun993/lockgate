#if os(macOS)
import Foundation

/// 进程巡检专用的短时缓存。
///
/// 巡检每 2 秒运行一次，其中大部分工作是对几百个进程的可执行路径重复做相同的文件系统查询。
/// 这里把三类结论保留 `lifetime` 秒：
/// - 可执行路径规范化后的结果；
/// - 可执行路径是否位于某个 Claude Desktop 应用包内；
/// - 不依赖进程列表的安装位置扫描（设置中的路径、系统登记的应用、各处的 CLI 命令）。
///
/// 新出现的 Claude 不会因为缓存被漏掉：
/// - 没有缓存的可执行路径当场判定。
/// - 只要出现上一次巡检时不在运行的可执行路径，安装位置扫描就立即重做：
///   新安装、升级或重装的 Claude 要产生影响，必然先有进程从这样的路径启动。
/// - 「不属于 Claude Desktop」只在结论确定时缓存；应用包读不出标识或不完整（例如正在更新）时每次重新判定。
///
/// 仍然存在的滞后：一个持续运行的进程，其路径的归属中途发生变化（应用包被原地换成另一个应用，
/// 或它之后才被登记为 Claude 命令）时，最多 `lifetime` 秒后才反映出来。
/// 用户主动发起的检查和急停会先调用 `reset()`，不受这一滞后影响。
final class InspectionCache {
    static let shared = InspectionCache()
    static let lifetime: TimeInterval = 30
    /// 单个表的条目上限。超过后先清理过期条目，仍然超过则整体清空。
    private static let capacity = 4096

    private struct Entry<Value> {
        let value: Value
        let stamp: TimeInterval
    }

    /// 单调时钟（睡眠期间继续走）：系统时间被调整不会让条目多活，睡眠醒来后条目自然过期。
    static func monotonicNow() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    /// 设置中只有这两项会影响安装位置扫描。
    private struct ScanKey: Hashable {
        let desktopApplicationPath: String
        let cliExecutablePath: String

        init(_ settings: LockgateSettings) {
            desktopApplicationPath = settings.desktopApplicationPath
            cliExecutablePath = settings.cliExecutablePath
        }
    }

    private let lock = NSLock()
    private let lifetime: TimeInterval
    private let now: () -> TimeInterval
    private var canonicalPaths: [String: Entry<String>] = [:]
    private var desktopApplications: [String: Entry<URL?>] = [:]
    private var scans: [ScanKey: Entry<ClaudeInstallations>] = [:]
    /// 上一次巡检时正在运行的可执行路径。
    private var runningExecutables: Set<String> = []
    /// 每次扫描结果作废时加一：作废之前开始的扫描不能再写回缓存。
    private var scanGeneration = 0

    init(lifetime: TimeInterval = InspectionCache.lifetime,
         now: @escaping () -> TimeInterval = InspectionCache.monotonicNow) {
        self.lifetime = lifetime
        self.now = now
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func isFresh(_ stamp: TimeInterval, at time: TimeInterval) -> Bool {
        let age = time - stamp
        return age >= 0 && age < lifetime
    }

    private func store<Value>(_ value: Value, for key: String, at time: TimeInterval,
                              in table: inout [String: Entry<Value>]) {
        if table.count >= Self.capacity {
            table = table.filter { isFresh($0.value.stamp, at: time) }
            if table.count >= Self.capacity { table.removeAll() }
        }
        table[key] = Entry(value: value, stamp: time)
    }

    func reset() {
        locked {
            canonicalPaths.removeAll()
            desktopApplications.removeAll()
            scans.removeAll()
            runningExecutables.removeAll()
            scanGeneration += 1
        }
    }

    func canonical(_ path: String) -> String {
        let time = now()
        if let hit = locked({ canonicalPaths[path] }), isFresh(hit.stamp, at: time) { return hit.value }
        let value = InstallationDiscovery.canonical(path)
        locked { store(value, for: path, at: time, in: &canonicalPaths) }
        return value
    }

    func desktopApplication(containingExecutable path: String) -> URL? {
        let time = now()
        if let hit = locked({ desktopApplications[path] }), isFresh(hit.stamp, at: time) { return hit.value }
        let membership = InstallationDiscovery.desktopMembership(containingExecutable: path)
        locked {
            if membership.application != nil || membership.definitive {
                store(membership.application, for: path, at: time, in: &desktopApplications)
            } else {
                desktopApplications[path] = nil
            }
        }
        return membership.application
    }

    /// 记下本次巡检看到的可执行路径。出现上一次巡检时不在运行的路径，安装位置扫描作废。
    /// 只和上一次比较，而不是和「曾经见过的」比较：一个路径运行过、被删除、重新安装后再启动，
    /// 也必须触发重新扫描。
    func observe(executables: Set<String>) {
        locked {
            if !executables.isSubset(of: runningExecutables) {
                scans.removeAll()
                scanGeneration += 1
            }
            runningExecutables = executables
        }
    }

    func installedLocations(settings: LockgateSettings,
                            scan: (LockgateSettings) -> ClaudeInstallations = {
                                InstallationDiscovery.installedLocations(settings: $0)
                            }) -> ClaudeInstallations {
        let key = ScanKey(settings)
        let time = now()
        let (hit, generation) = locked { (scans[key], scanGeneration) }
        if let hit, isFresh(hit.stamp, at: time) { return hit.value }
        let value = scan(settings)
        locked {
            if generation == scanGeneration { scans[key] = Entry(value: value, stamp: time) }
        }
        return value
    }

    /// 与 `InstallationDiscovery.discover(settings:processes:)` 结论相同，重复的查询走缓存。
    func installations(settings: LockgateSettings, processes: [ProcessIdentity]) -> ClaudeInstallations {
        let uid = getuid()
        observe(executables: Set(processes.lazy.filter { $0.uid == uid && $0.executableVerified }.map(\.executable)))
        return InstallationDiscovery.adding(processes: processes, to: installedLocations(settings: settings),
                                            desktopLookup: desktopApplication(containingExecutable:))
    }
}
#endif
