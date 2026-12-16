#if os(macOS)
import AppKit
import Foundation

public struct ClaudeInstallations {
    public var desktopApplications: [URL]
    public var cliCommands: [URL]
    public var nativeExecutables: Set<String>
    public var scriptEntrypoints: Set<String>

    public init(desktopApplications: [URL] = [], cliCommands: [URL] = [],
                nativeExecutables: Set<String> = [], scriptEntrypoints: Set<String> = []) {
        self.desktopApplications = desktopApplications
        self.cliCommands = cliCommands
        self.nativeExecutables = nativeExecutables
        self.scriptEntrypoints = scriptEntrypoints
    }

    /// `canonical` 可替换为带缓存的版本：巡检要对每个进程调用一次，默认实现每次都要访问文件系统。
    public func containsDesktopExecutable(_ path: String,
                                          canonical: (String) -> String = InstallationDiscovery.canonical) -> Bool {
        let path = canonical(path)
        return desktopApplications.contains {
            let root = canonical($0.appendingPathComponent("Contents").path) + "/"
            return path.hasPrefix(root)
        }
    }
}

public enum InstallationDiscovery {
    // Application/package identities are stable product identifiers, not machine-specific paths.
    public static let desktopBundleIdentifier = "com.anthropic.claudefordesktop"
    public static let cliPackageName = "@anthropic-ai/claude-code"

    public static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 1_048_576, let data = try? Data(contentsOf: url),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return values
    }

    /// 直接读取应用包的 Info.plist。不经过 `Bundle`：它在进程存活期间一直沿用第一次读到的内容，
    /// 应用包被原地替换、或安装到一半时被读过一次之后，结论就再也不会更新。
    static func bundleInfo(_ application: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: application.appendingPathComponent("Contents/Info.plist")),
              data.count <= 1_048_576,
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return values
    }

    /// 应用包的主程序：`Contents/MacOS/<CFBundleExecutable>`，未声明时取应用包名称。
    static func bundleExecutable(_ application: URL, info: [String: Any]) -> URL? {
        let name = info["CFBundleExecutable"] as? String ?? application.deletingPathExtension().lastPathComponent
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0") else { return nil }
        return application.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
    }

    public static func validatedDesktopApplication(_ url: URL) -> URL? {
        let url = URL(fileURLWithPath: canonical(url.path), isDirectory: true)
        guard url.pathExtension.lowercased() == "app", let info = bundleInfo(url),
              info["CFBundleIdentifier"] as? String == desktopBundleIdentifier,
              let executable = bundleExecutable(url, info: info),
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return url
    }

    public static func desktopApplication(containingExecutable path: String) -> URL? {
        desktopMembership(containingExecutable: path).application
    }

    /// 与 `desktopApplication(containingExecutable:)` 结论相同，另外说明「不属于」是否确定。
    /// 路径上的某个 `.app` 读不到标识，或标识是 Claude Desktop 但暂时不完整（例如正在安装或更新）时，
    /// 结论不确定：下次检查可能就不同，调用方不应缓存。
    static func desktopMembership(containingExecutable path: String) -> (application: URL?, definitive: Bool) {
        var parent = URL(fileURLWithPath: canonical(path)).deletingLastPathComponent()
        var definitive = true
        for _ in 0..<24 {
            if parent.pathExtension.lowercased() == "app" {
                if let app = validatedDesktopApplication(parent) { return (app, true) }
                let identifier = bundleInfo(parent)?["CFBundleIdentifier"] as? String
                if identifier == nil || identifier == desktopBundleIdentifier { definitive = false }
            }
            let next = parent.deletingLastPathComponent()
            if next == parent { break }
            parent = next
        }
        return (nil, definitive)
    }

    private static func versionBinDirectories(_ root: URL, suffix: String = "bin") -> [URL] {
        guard let children = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        return children.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(256).compactMap {
            guard (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            return $0.appendingPathComponent(suffix, isDirectory: true)
        }
    }

    static func commandCandidates(home: URL, environment: [String: String], customPath: String) -> [URL] {
        var candidates: [URL] = []
        if !customPath.isEmpty { candidates.append(URL(fileURLWithPath: canonical(customPath))) }
        var directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            .filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0, isDirectory: true) }
        directories += [home.appendingPathComponent(".local/bin"), URL(fileURLWithPath: "/opt/homebrew/bin"),
                        URL(fileURLWithPath: "/usr/local/bin"), home.appendingPathComponent(".claude/local"),
                        home.appendingPathComponent(".npm-global/bin"), home.appendingPathComponent(".volta/bin"),
                        home.appendingPathComponent(".asdf/shims"), home.appendingPathComponent(".local/share/mise/shims")]
        for key in ["NPM_CONFIG_PREFIX", "npm_config_prefix", "VOLTA_HOME"] {
            if let value = environment[key], value.hasPrefix("/") {
                directories.append(URL(fileURLWithPath: value).appendingPathComponent("bin"))
            }
        }
        let nvm = environment["NVM_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".nvm")
        let asdf = environment["ASDF_DATA_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".asdf")
        directories += versionBinDirectories(nvm.appendingPathComponent("versions/node"))
        directories += versionBinDirectories(asdf.appendingPathComponent("installs/nodejs"))
        directories += versionBinDirectories(home.appendingPathComponent(".local/share/mise/installs/node"))
        directories += versionBinDirectories(home.appendingPathComponent(".local/share/fnm/node-versions"), suffix: "installation/bin")
        directories += versionBinDirectories(home.appendingPathComponent(".fnm/node-versions"), suffix: "installation/bin")
        candidates += directories.map { $0.appendingPathComponent("claude") }
        var seen: Set<String> = []
        return candidates.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func packageEntrypoint(containing path: String) -> String? {
        let candidate = URL(fileURLWithPath: canonical(path))
        var directory = candidate.deletingLastPathComponent()
        for _ in 0..<8 {
            let manifest = directory.appendingPathComponent("package.json")
            if let values = readJSON(manifest), values["name"] as? String == cliPackageName {
                let bin: String?
                if let mapping = values["bin"] as? [String: String] { bin = mapping["claude"] }
                else { bin = values["bin"] as? String }
                guard let bin, !bin.hasPrefix("/"), !bin.contains("\0") else { return nil }
                let root = canonical(directory.path) + "/"
                let entry = canonical(directory.appendingPathComponent(bin).path)
                guard entry.hasPrefix(root), entry == candidate.path,
                      FileManager.default.fileExists(atPath: entry) else { return nil }
                return entry
            }
            let parent = directory.deletingLastPathComponent()
            if parent == directory { break }
            directory = parent
        }
        return nil
    }

    static func scriptArgument(_ arguments: [String], workingDirectory: String? = nil) -> String? {
        guard arguments.count > 1 else { return nil }
        let runtime = URL(fileURLWithPath: arguments[0]).lastPathComponent.lowercased()
        var index = 1
        if runtime == "bun", arguments[index] == "run" { index += 1 }
        let valueOptions: Set<String> = ["-r", "--require", "--import", "--loader", "--experimental-loader", "--conditions", "-C"]
        let booleanOptions: Set<String> = ["--no-warnings", "--trace-warnings", "--enable-source-maps", "--inspect", "--inspect-brk", "--experimental-modules"]
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" { index += 1; break }
            if ["-e", "--eval", "-p", "--print"].contains(argument)
                || argument.hasPrefix("--eval=") || argument.hasPrefix("--print=") { return nil }
            if valueOptions.contains(argument) { index += 2; continue }
            if booleanOptions.contains(argument) || (argument.hasPrefix("--") && argument.contains("=")) {
                index += 1; continue
            }
            if argument.hasPrefix("-") { return nil }
            break
        }
        guard index < arguments.count else { return nil }
        let path = arguments[index]
        guard !path.isEmpty, !path.contains("\0"), !path.contains("://") else { return nil }
        if path.hasPrefix("/") { return canonical(path) }
        guard let workingDirectory, workingDirectory.hasPrefix("/") else { return nil }
        return canonical(URL(fileURLWithPath: workingDirectory).appendingPathComponent(path).path)
    }

    static func isNativeExecutable(_ path: String) -> Bool {
        guard !["node", "bun"].contains(URL(fileURLWithPath: path).lastPathComponent.lowercased()),
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        let magic = [UInt8](data)
        return [[0xcf, 0xfa, 0xed, 0xfe], [0xce, 0xfa, 0xed, 0xfe], [0xfe, 0xed, 0xfa, 0xcf],
                [0xfe, 0xed, 0xfa, 0xce], [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
                [0xca, 0xfe, 0xba, 0xbf]].contains(magic)
    }

    public static func discover(settings: LockgateSettings = LockgateSettings(),
                                processes: [ProcessIdentity] = [],
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ClaudeInstallations {
        adding(processes: processes,
               to: installedLocations(settings: settings, environment: environment, home: home),
               desktopLookup: desktopApplication(containingExecutable:))
    }

    /// 在已知安装位置的基础上，补上由运行中进程的可执行路径反推出的 Claude Desktop。
    /// `desktopLookup` 可替换为带缓存的版本。
    static func adding(processes: [ProcessIdentity], to located: ClaudeInstallations,
                       desktopLookup: (String) -> URL?) -> ClaudeInstallations {
        var result = located
        var candidateSeen: Set<String> = []
        let candidates = processes.filter { $0.uid == getuid() && $0.executableVerified }
            .compactMap { desktopLookup($0.executable) }
            // 同一个应用通常有多个辅助进程，逐个重复校验没有意义。
            .filter { candidateSeen.insert($0.path).inserted }
        var desktopSeen = Set(result.desktopApplications.map(\.path))
        result.desktopApplications += candidates.compactMap(validatedDesktopApplication)
            .filter { desktopSeen.insert($0.path).inserted }
        return result
    }

    /// 不依赖进程列表的安装位置：设置中填写的路径、系统登记的 Claude Desktop、各处可找到的 CLI 命令。
    static func installedLocations(settings: LockgateSettings,
                                   environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ClaudeInstallations {
        var result = ClaudeInstallations()
        var desktopCandidates: [URL] = []
        if !settings.desktopApplicationPath.isEmpty {
            desktopCandidates.append(URL(fileURLWithPath: canonical(settings.desktopApplicationPath)))
        }
        desktopCandidates += NSWorkspace.shared.urlsForApplications(withBundleIdentifier: desktopBundleIdentifier)
        desktopCandidates += NSRunningApplication.runningApplications(withBundleIdentifier: desktopBundleIdentifier).compactMap(\.bundleURL)
        var desktopSeen: Set<String> = []
        result.desktopApplications = desktopCandidates.compactMap(validatedDesktopApplication)
            .filter { desktopSeen.insert($0.path).inserted }

        var executableSeen: Set<String> = []
        for command in commandCandidates(home: home, environment: environment, customPath: settings.cliExecutablePath) {
            guard FileManager.default.isExecutableFile(atPath: command.path) else { continue }
            let actual = canonical(command.path)
            guard executableSeen.insert(actual).inserted else { continue }
            result.cliCommands.append(command.standardizedFileURL)
            if let script = packageEntrypoint(containing: actual) {
                result.scriptEntrypoints.insert(script)
            } else if isNativeExecutable(actual) {
                result.nativeExecutables.insert(actual)
            }
        }
        // Keep older native installations observable after the current symlink changes on upgrade.
        let versions = home.appendingPathComponent(".local/share/claude/versions")
        if let files = try? FileManager.default.contentsOfDirectory(at: versions,
            includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for file in files.prefix(256) where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: file.path) && isNativeExecutable(file.path) {
                result.nativeExecutables.insert(canonical(file.path))
            }
        }
        return result
    }
}
#endif
