import CryptoKit
import Foundation
import IOKit
import LockgateCore
import SystemConfiguration

/// 多设备用量同步的设置，存在状态目录的 `usage-sync.json` 里（含访问令牌，只让当前用户读）。
struct UsageSyncSettings: Codable, Equatable {
    static let fileName = "usage-sync.json"

    var enabled = false
    var address = ""
    var token = ""
    /// 这台机器在服务端的标识。
    var deviceID = UsageSyncSettings.hardwareDeviceID() ?? UUID().uuidString.lowercased()
    /// 显示在其他设备上的名称。
    var deviceName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    var includeProjects = false

    init() {}

    /// 文件里缺少的项取默认值：以后的版本增减设置项时，已有的地址和令牌不会因为读不出来而丢失。
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        address = try values.decodeIfPresent(String.self, forKey: .address) ?? ""
        token = try values.decodeIfPresent(String.self, forKey: .token) ?? ""
        if let stored = try values.decodeIfPresent(String.self, forKey: .deviceID) { deviceID = stored }
        if let stored = try values.decodeIfPresent(String.self, forKey: .deviceName) { deviceName = stored }
        includeProjects = try values.decodeIfPresent(Bool.self, forKey: .includeProjects) ?? false
    }

    /// 由硬件标识和用户名算出：同一台机器的同一个用户始终得到同一个标识，重装或清空设置后不会在服务端多出一台机器，
    /// 把设置迁移到另一台机器也不会和原机器混在一起。上传的是哈希，不是硬件标识本身。读不到硬件标识时返回 nil。
    static func hardwareDeviceID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { if service != 0 { IOObjectRelease(service) } }
        guard service != 0,
              let hardware = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String else {
            return nil
        }
        let digest = SHA256.hash(data: Data("lockgate-usage:\(hardware):\(NSUserName())".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func load(from directory: URL) -> UsageSyncSettings {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              var settings = try? JSONDecoder().decode(UsageSyncSettings.self, from: data) else {
            return UsageSyncSettings()
        }
        // 标识按当前机器重新计算：从别的机器迁移来的设置文件不沿用原机器的标识。
        // 读不到硬件标识时沿用文件里存的那个，不会每次启动都在服务端多出一台机器。
        if let hardware = hardwareDeviceID() { settings.deviceID = hardware }
        return settings
    }

    func save(to directory: URL) throws {
        let file = directory.appendingPathComponent(Self.fileName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// 去掉首尾空白后的设置。
    var trimmed: UsageSyncSettings {
        var copy = self
        copy.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    /// 开启同步时地址、令牌和名称必须可用；关闭时不检查，方便先存下填了一半的内容。
    var validationError: String? {
        guard enabled else { return nil }
        if let error = UsageSyncServer.validationError(address: address, token: token) { return error }
        let name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        // 按 Unicode 码位计数，与服务端的算法一致（一个带修饰的表情可能占好几个码位）。
        if name.isEmpty || name.unicodeScalars.count > 80 { return "请填写本机名称（不超过 80 个字符）。" }
        return nil
    }

    var server: UsageSyncServer? { UsageSyncServer(address: address, token: token) }
}
