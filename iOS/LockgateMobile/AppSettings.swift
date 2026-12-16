import Foundation
import LockgateCore
import Security

/// 应用设置。服务端地址和目标地区存在 UserDefaults，访问令牌存在钥匙串。
@MainActor
final class AppSettings: ObservableObject {
    private static let addressKey = "usageServerAddress"
    private static let countryKey = "targetCountry"
    private static let tokenAccount = "usage-server-token"

    @Published private(set) var serverAddress: String
    @Published private(set) var token: String
    /// 期望的出口地区（两位国家代码）；留空表示不比较。
    @Published var targetCountry: String {
        didSet { UserDefaults.standard.set(targetCountry, forKey: Self.countryKey) }
    }

    init() {
        serverAddress = UserDefaults.standard.string(forKey: Self.addressKey) ?? ""
        targetCountry = UserDefaults.standard.string(forKey: Self.countryKey) ?? ""
        token = Keychain.read(account: Self.tokenAccount) ?? ""
        #if DEBUG
        // 调试构建可以用启动参数直接保存服务端（`-debugServerAddress … -debugUsageToken …`），
        // 在模拟器里免去手动输入；正式构建不读取。
        if let address = UserDefaults.standard.string(forKey: "debugServerAddress"),
           let debugToken = UserDefaults.standard.string(forKey: "debugUsageToken") {
            _ = saveServer(address: address, token: debugToken)
        }
        #endif
    }

    /// 地址和令牌都可用时才有值。
    var server: UsageSyncServer? { UsageSyncServer(address: serverAddress, token: token) }

    /// 保存服务端地址和令牌。不可用时返回原因，不做更改。
    func saveServer(address: String, token: String) -> String? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = UsageSyncServer.validationError(address: address, token: token) { return error }
        guard Keychain.write(token, account: Self.tokenAccount) else { return "无法把访问令牌存入钥匙串。" }
        UserDefaults.standard.set(address, forKey: Self.addressKey)
        serverAddress = address
        self.token = token
        return nil
    }

    func removeServer() {
        Keychain.delete(account: Self.tokenAccount)
        UserDefaults.standard.removeObject(forKey: Self.addressKey)
        serverAddress = ""
        token = ""
    }

    /// 目标地区写法正确（两位大写字母）时返回它，否则返回 nil。
    var validTargetCountry: String? {
        targetCountry.count == 2 && targetCountry.utf8.allSatisfy { (65...90).contains($0) } ? targetCountry : nil
    }
}

/// 钥匙串里的一条通用密码，只在本机解锁后可读，不随备份迁移到其他设备。
enum Keychain {
    private static let service = "dev.local.lockgate.mobile"

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func read(account: String) -> String? {
        var query = query(account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 已有条目时原地更新，没有时才新建：写入失败不会丢掉原来的值。
    @discardableResult
    static func write(_ value: String, account: String) -> Bool {
        let attributes: [CFString: Any] = [
            kSecValueData: Data(value.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        let item = query(account).merging(attributes) { _, new in new }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
