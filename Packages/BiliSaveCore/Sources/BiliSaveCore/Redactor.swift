import Foundation

/// 日志与历史记录的脱敏层。
///
/// 硬性要求：Cookie / Authorization / 带签名媒体 URL / 手机号 / 邮箱
/// 不得以任何形式出现在日志、历史、崩溃信息里。
public enum Redactor {

    private static let rules: [(pattern: String, replacement: String)] = [
        // Cookie 请求头
        (#"(?i)((?:set-)?cookie\s*[:=]\s*)([^\r\n]+)"#, "$1<redacted-cookie>"),
        // Authorization / Bearer
        (#"(?i)(authorization\s*[:=]\s*)([^\r\n]+)"#, "$1<redacted-auth>"),
        (#"(?i)(bearer\s+)([A-Za-z0-9._\-+/=]{8,})"#, "$1<redacted-token>"),
        // 常见敏感查询参数
        (#"(?i)([?&](?:token|access_token|refresh_token|sig|sign|signature|expire|x-expires|auth_key|authkey|sessionid|sessdata|bili_jct|dedeuserid|playauth|mkey|policy|key)=)([^&\s"']+)"#, "$1<redacted>"),
        // JSON 字段形式的凭证
        (#"(?i)("(?:cookie|authorization|token|sessdata|bili_jct|sessionid)"\s*:\s*")([^"]*)(")"#, "$1<redacted>$3"),
        // 手机号
        (#"(?<!\d)(1[3-9]\d)(\d{4})(\d{4})(?!\d)"#, "$1****$3"),
        // 邮箱
        (#"([A-Za-z0-9._%+\-]{2})[A-Za-z0-9._%+\-]*(@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})"#, "$1***$2")
    ]

    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: rule.replacement)
        }
        return result
    }

    /// 只保留 scheme + host + path，所有 query 值替换为 ***
    public static func redactURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<invalid-url>"
        }
        if let items = components.queryItems, !items.isEmpty {
            components.queryItems = items.map { URLQueryItem(name: $0.name, value: "***") }
        }
        components.user = nil
        components.password = nil
        let string = components.string ?? url.absoluteString
        return redact(string)
    }

    /// 展示用掩码：abcd…wxyz
    public static func maskToken(_ token: String) -> String {
        guard token.count > 8 else { return "***" }
        return token.prefix(4) + "…" + token.suffix(4)
    }

    /// 安全的主机展示（不含路径，避免签名信息泄露）
    public static func hostOnly(_ url: URL) -> String {
        url.host ?? "unknown-host"
    }
}
