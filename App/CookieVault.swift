import Foundation
import Security

/// 可序列化的 Cookie。只保留后续请求所需的字段，不保存原始响应头。
struct StoredCookie: Codable, Hashable, Sendable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expiresAt: Date?
    let isSecure: Bool
    let isHTTPOnly: Bool

    init?(cookie: HTTPCookie) {
        guard !cookie.name.isEmpty else { return nil }
        self.name = cookie.name
        self.value = cookie.value
        self.domain = cookie.domain
        self.path = cookie.path.isEmpty ? "/" : cookie.path
        self.expiresAt = cookie.expiresDate
        self.isSecure = cookie.isSecure
        self.isHTTPOnly = cookie.isHTTPOnly
    }

    var isExpired: Bool {
        if let expiresAt { return expiresAt < Date() }
        return false
    }

    /// 严格按域匹配，禁止把 platform cookie 发到 CDN 或第三方
    func applies(to host: String) -> Bool {
        let base = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return HostMatcher.matches(host, domain: base)
    }
}

enum CookieVaultError: LocalizedError {
    case keychain(OSStatus)
    case encoding

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "钥匙串写入失败（\(status)）"
        case .encoding:
            return "Cookie 序列化失败"
        }
    }
}

/// 按平台隔离的 Cookie 仓库。
///
/// 存放位置：Keychain，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// —— 只在本机可用，不随 iCloud/iTunes 备份迁移到其他设备。
final class CookieVault {

    private let service = "com.bilisave.pro.cookies"

    func save(_ cookies: [StoredCookie], for platform: Platform) throws {
        guard let data = try? JSONEncoder().encode(cookies) else {
            throw CookieVaultError.encoding
        }
        try write(data, account: platform.rawValue)
        AppLog.info(AppLog.auth, "已保存 \(cookies.count) 条 \(platform.fileTag) 会话 Cookie")
    }

    func load(for platform: Platform) -> [StoredCookie] {
        guard let data = read(account: platform.rawValue),
              let cookies = try? JSONDecoder().decode([StoredCookie].self, from: data) else {
            return []
        }
        return cookies.filter { !$0.isExpired }
    }

    func remove(for platform: Platform) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: platform.rawValue
        ]
        SecItemDelete(query as CFDictionary)
        AppLog.info(AppLog.auth, "已清除 \(platform.fileTag) 本地会话")
    }

    func removeAll() {
        Platform.allCases.forEach { remove(for: $0) }
    }

    // MARK: - Keychain

    private func write(_ data: Data, account: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)

        var attributes = base
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CookieVaultError.keychain(status)
        }
    }

    private func read(account: String) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        query[kSecAttrService as String] = service

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }
}

extension Platform {
    var accountID: String {
        switch self {
        case .x: "twitter"
        case .wechatChannels: "yuanbao"
        default: rawValue
        }
    }
}

/// 登录态门面。UI 只依赖这里，不直接碰 Keychain。
@MainActor
final class AuthSessionStore: ObservableObject {

    @Published private(set) var loggedIn: Set<Platform> = []

    private let vault: CookieVault

    init(vault: CookieVault = CookieVault()) {
        self.vault = vault
        refresh()
    }

    func refresh() {
        var result = Set<Platform>()
        for platform in Platform.allCases where hasSessionCookie(platform) {
            result.insert(platform)
        }
        loggedIn = result
    }

    func isLoggedIn(_ platform: Platform) -> Bool {
        loggedIn.contains(platform)
    }

    func cookies(for platform: Platform) -> [StoredCookie] {
        vault.load(for: platform)
    }

    /// 仅当请求主机属于该平台 apiHosts 时才返回 Cookie 头
    func cookieHeader(for platform: Platform, host: String) -> String? {
        guard HostMatcher.hostMatchesAny(host, domains: platform.apiHosts) else { return nil }
        let applicable = vault.load(for: platform).filter { $0.applies(to: host) && !$0.isExpired }
        guard !applicable.isEmpty else { return nil }
        return applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    func store(cookies: [StoredCookie], for platform: Platform) throws {
        try vault.save(cookies, for: platform)
        refresh()
        AppLog.info(AppLog.auth, "\(platform.fileTag) 登录态已更新：\(isLoggedIn(platform))")
    }

    func logout(_ platform: Platform) {
        vault.remove(for: platform)
        refresh()
    }

    func logoutAll() {
        vault.removeAll()
        loggedIn = []
    }

    /// 各平台判定登录态的关键 Cookie 名（不同平台机制不同，不能一概而论）
    private func hasSessionCookie(_ platform: Platform) -> Bool {
        let cookies = vault.load(for: platform)
        guard !cookies.isEmpty else { return false }
        let names = Set(cookies.map(\.name))
        switch platform {
        case .bilibili:
            return names.contains("SESSDATA")
        case .xiaohongshu:
            return names.contains("web_session") || names.contains("a1")
        case .x:
            return names.contains("auth_token")
        case .instagram:
            return names.contains("sessionid")
        case .douyin:
            return names.contains("sessionid") || names.contains("sessionid_ss") || names.contains("ttwid")
        case .tiktok:
            return names.contains("sessionid") || names.contains("sid_tt")
        case .wechatChannels:
            let keys = cookies.filter { $0.applies(to: "yuanbao.tencent.com") && !$0.value.isEmpty }.map(\.name)
            return Set(keys).isSuperset(of: ["hy_user", "hy_token"])
        }
    }
}
