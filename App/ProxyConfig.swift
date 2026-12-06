import Foundation
import Security

/// 网络代理配置。
///
/// 作用范围（刻意划清）：
/// - **生效**：平台解析（`HTTPClient`）、直链/嗅探下载、GM_xmlhttpRequest 代理、内嵌 Python（yt-dlp 走环境变量）；
/// - **不生效**：内置浏览器的 WKWebView —— iOS 没有公开 API 给单个 WKWebView 设代理，
///   要整机级代理只能上 Network Extension（需要额外权限与 profile）。这一点在设置页写清楚。
struct ProxyConfig: Equatable {

    enum Kind: String, CaseIterable, Identifiable {
        case http
        case socks5

        var id: String { rawValue }
        var label: String {
            switch self {
            case .http: return "HTTP / HTTPS"
            case .socks5: return "SOCKS5"
            }
        }
    }

    var enabled: Bool = false
    var kind: Kind = .http
    var host: String = ""
    var port: Int = 0
    var username: String = ""
    var password: String = ""

    var isValid: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(port)
    }

    var isActive: Bool { enabled && isValid }

    /// 注入到 URLSession 的代理字典
    func apply(to configuration: URLSessionConfiguration) {
        guard isActive else { return }

        switch kind {
        case .http:
            let dict: [AnyHashable: Any] = [
                kCFNetworkProxiesHTTPEnable: 1,
                kCFNetworkProxiesHTTPProxy: host,
                kCFNetworkProxiesHTTPPort: port,
                // HTTPS 走同一台代理（CONNECT 隧道）
                "HTTPSEnable": 1,
                "HTTPSProxy": host,
                "HTTPSPort": port,
            ]
            configuration.connectionProxyDictionary = dict

        case .socks5:
            // iOS 上 kCFNetworkProxiesSOCKS* 常量不可用（macOS 专属），
            // 但 connectionProxyDictionary 认这三个字符串键。
            configuration.connectionProxyDictionary = [
                "SOCKSEnable": 1,
                "SOCKSProxy": host,
                "SOCKSPort": port,
            ]
        }

        // 账号密码：CFNetwork 认这两个键（SOCKS5 不支持鉴权，只有 HTTP 代理有效）
        if kind == .http, !username.isEmpty {
            var dict = configuration.connectionProxyDictionary ?? [:]
            dict[kCFProxyUsernameKey as String] = username
            dict[kCFProxyPasswordKey as String] = password
            configuration.connectionProxyDictionary = dict
        }

        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    }

    /// 给内嵌 Python（yt-dlp / urllib）用的环境变量
    var environmentVariables: [String: String] {
        guard isActive else { return [:] }
        let scheme = kind == .socks5 ? "socks5" : "http"
        let auth = username.isEmpty ? "" : "\(username):\(password)@"
        let value = "\(scheme)://\(auth)\(host):\(port)"
        return [
            "http_proxy": value,
            "https_proxy": value,
            "HTTP_PROXY": value,
            "HTTPS_PROXY": value,
            "all_proxy": value,
            "ALL_PROXY": value,
        ]
    }
}

/// 代理配置的存取。主机/端口在 UserDefaults（无敏感信息），密码单独进 Keychain。
enum ProxyStore {

    private enum Key {
        static let enabled = "settings.proxyEnabled"
        static let kind = "settings.proxyKind"
        static let host = "settings.proxyHost"
        static let port = "settings.proxyPort"
        static let username = "settings.proxyUsername"
    }

    private static let service = "com.bilisave.proxy"
    private static let account = "proxy.password"

    /// 密码读得比较频繁（每次建 session），缓存一份避免反复打钥匙串
    private static var cachedPassword: String?

    static func load(from defaults: UserDefaults = .standard) -> ProxyConfig {
        ProxyConfig(
            enabled: defaults.bool(forKey: Key.enabled),
            kind: ProxyConfig.Kind(rawValue: defaults.string(forKey: Key.kind) ?? "") ?? .http,
            host: defaults.string(forKey: Key.host) ?? "",
            port: defaults.integer(forKey: Key.port),
            username: defaults.string(forKey: Key.username) ?? "",
            password: password()
        )
    }

    /// 当前生效的代理（每次都读一遍，改动即时生效）
    static var current: ProxyConfig { load() }

    /// 建一个按当前代理配置好的 session（**调用方要用完 invalidate**）
    static func session(timeout: TimeInterval = 30,
                        resourceTimeout: TimeInterval = 60 * 60 * 3,
                        configuration base: URLSessionConfiguration? = nil) -> URLSession {
        let config = base ?? URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = resourceTimeout
        current.apply(to: config)
        return URLSession(configuration: config)
    }

    /// 复用的共享会话。
    ///
    /// 原来每次下载都 `ProxyStore.session()` 新建一个 URLSession 却从不 invalidate，
    /// 每个任务都会泄漏一个 session（含 TLS 缓存与连接）。这里改成按配置指纹缓存：
    /// 配置不变就复用，变了就把旧会话 `finishTasksAndInvalidate()` 后重建。
    private static let lock = NSLock()
    private static var cached: (fingerprint: String, session: URLSession)?

    static var sharedSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        let config = current
        let key = "\(config.isActive)|\(config.kind.rawValue)|\(config.host)|\(config.port)|\(config.username)|\(config.password)"
        if let hit = cached, hit.fingerprint == key { return hit.session }

        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 60
        sessionConfig.timeoutIntervalForResource = 60 * 60 * 3
        sessionConfig.httpMaximumConnectionsPerHost = 8
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.apply(to: sessionConfig)

        let old = cached?.session
        let newSession = URLSession(configuration: sessionConfig)
        cached = (key, newSession)
        // 配置变了才回收旧会话；等它手上的任务跑完再失效
        old?.finishTasksAndInvalidate()
        return newSession
    }

    /// 把代理写进进程环境变量，内嵌 Python（yt-dlp）启动时继承
    static func exportEnvironment() {
        let env = current.environmentVariables
        guard !env.isEmpty else { return }
        for (key, value) in env {
            setenv(key, value, 1)
        }
        dlog("代理：已注入环境变量（\(current.kind.rawValue) \(current.host):\(current.port)）")
    }

    // MARK: - Keychain

    static func password() -> String {
        if let cachedPassword { return cachedPassword }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            cachedPassword = ""
            return ""
        }
        cachedPassword = value
        return value
    }

    static func savePassword(_ value: String) {
        cachedPassword = value
        guard !value.isEmpty else {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ] as CFDictionary)
            return
        }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        } else {
            var add = query
            add.merge(attributes) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
