import Foundation

public enum URLGuardError: Error, LocalizedError, Equatable {
    case unsupportedScheme(String)
    case credentialsInURL
    case blockedHost(String)
    case privateAddress(String)
    case tooManyRedirects(Int)
    case malformedURL

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let scheme):
            return "不支持的协议：\(scheme)。只允许 http/https 网络资源。"
        case .credentialsInURL:
            return "URL 中内嵌了账号密码，已拒绝访问。"
        case .blockedHost(let host):
            return "主机 \(host) 不在该平台的可信域名白名单内，已拒绝访问。"
        case .privateAddress(let host):
            return "目标地址 \(host) 属于本机或内网地址，已拒绝访问。"
        case .tooManyRedirects(let count):
            return "重定向次数超过上限（\(count) 次），已中止。"
        case .malformedURL:
            return "URL 格式不合法。"
        }
    }
}

/// 下载与解析前的 URL 安全闸门。
///
/// 三条硬规则（对应需求「下载规则」）：
/// 1. 仅 http/https，拒绝 file:// / data: / javascript: / ftp://；
/// 2. 拒绝内网与本机地址，避免被重定向到本地资源；
/// 3. 每次重定向都重新校验目标主机，且限制跳转次数。
public struct URLGuard: Sendable {

    public var allowedSchemes: Set<String>
    public var maxRedirects: Int

    public init(allowedSchemes: Set<String> = ["https", "http"], maxRedirects: Int = 5) {
        self.allowedSchemes = allowedSchemes
        self.maxRedirects = maxRedirects
    }

    public func validate(_ url: URL, allowedHosts: [String]? = nil) throws {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            throw URLGuardError.malformedURL
        }
        guard allowedSchemes.contains(scheme) else {
            throw URLGuardError.unsupportedScheme(scheme)
        }
        guard url.user == nil, url.password == nil else {
            throw URLGuardError.credentialsInURL
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw URLGuardError.malformedURL
        }
        if Self.isPrivateOrLocalHost(host) {
            throw URLGuardError.privateAddress(host)
        }
        if let allowedHosts, !allowedHosts.isEmpty {
            guard HostMatcher.hostMatchesAny(host, domains: allowedHosts) else {
                throw URLGuardError.blockedHost(host)
            }
        }
    }

    /// 重定向校验：目标必须仍然合法，且次数不超限
    public func validateRedirect(to url: URL, hop: Int, allowedHosts: [String]?) throws {
        guard hop <= maxRedirects else {
            throw URLGuardError.tooManyRedirects(maxRedirects)
        }
        try validate(url, allowedHosts: allowedHosts)
    }

    public static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".local") || h == "0.0.0.0" { return true }
        if h == "::1" || h == "fe80::1" { return true }
        if h.hasPrefix("fc") || h.hasPrefix("fd") { return true } // IPv6 ULA

        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (127, _): return true
        case (0, _): return true
        case (169, 254): return true
        case (192, 168): return true
        case (172, let second) where (16...31).contains(second): return true
        default: return false
        }
    }
}
