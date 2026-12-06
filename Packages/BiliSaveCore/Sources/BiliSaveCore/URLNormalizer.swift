import Foundation

/// URL 规范化：统一 https、小写主机、去掉跟踪参数、保留平台必需参数。
///
/// 设计约束：
/// - 绝不改写 path，避免把 `/video/BV...` 改坏；
/// - 小红书必须保留 `xsec_token` / `xsec_source`，否则公开笔记会 404；
/// - B 站可去掉 `spm_id_from` / `vd_source` 等纯统计参数。
public enum URLNormalizer {

    /// 纯统计/分享追踪参数，移除后不影响内容获取。
    public static let trackingQueryKeys: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term",
        "spm_id_from", "from_spmid", "vd_source", "share_source", "share_medium",
        "share_plat", "share_session_id", "share_tag", "share_from", "share_times",
        "timestamp", "unique_k", "bbuniqueid", "up_id", "is_from_webapp",
        "sender_device", "web_page", "app_platform", "plat_id", "share_referer",
        "refer_share_id", "refer_share_uin", "refer_share_channel", "refer_share_form",
        "tt_from", "source", "_r", "share_token"
    ]

    /// 必须保留的平台参数（即使命中上面的集合）
    public static let preservedQueryKeys: Set<String> = [
        "xsec_token", "xsec_source", "modal_id", "bvid", "aid", "cid", "p", "t"
    ]

    public static func canonicalize(_ url: URL, for platform: Platform?) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        // 1. 协议统一为 https（个别平台只支持 https）
        if components.scheme?.lowercased() != "https" {
            components.scheme = "https"
        }

        // 2. 主机小写、去默认端口
        if let host = components.host {
            components.host = host.lowercased()
        }
        if components.port == 443 || components.port == 80 {
            components.port = nil
        }

        // 3. 查询参数清洗（保持原有顺序，避免某些签名接口对顺序敏感）
        if let items = components.queryItems, !items.isEmpty {
            let filtered = items.filter { item in
                let key = item.name.lowercased()
                if preservedQueryKeys.contains(key) { return true }
                return !trackingQueryKeys.contains(key)
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }

        // 4. 去掉空 fragment（小红书用 # 后的内容做路由，保留非空 fragment）
        if let fragment = components.fragment, fragment.isEmpty {
            components.fragment = nil
        }

        return components.url ?? url
    }

    /// 去重键：忽略 www./m./v. 前缀差异与尾部斜杠。
    public static func dedupKey(_ url: URL) -> String {
        guard let host = url.host?.lowercased() else { return url.absoluteString }
        var normalizedHost = host
        for prefix in ["www.", "m.", "mobile."] where normalizedHost.hasPrefix(prefix) {
            normalizedHost = String(normalizedHost.dropFirst(prefix.count))
            break
        }
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        var key = normalizedHost + path
        if let query = url.query, !query.isEmpty {
            key += "?" + query
        }
        return key
    }

    /// 从任意 URL 中取 contentId 的外层入口
    public static func contentId(in url: URL, platform: Platform) -> String? {
        ContentIDExtractor.extract(from: url, platform: platform)
    }
}

/// 各平台 contentId 提取规则。识别阶段完全离线，不发起网络请求。
public enum ContentIDExtractor {

    public static func extract(from url: URL, platform: Platform) -> String? {
        let path = url.path
        let query = url.query ?? ""
        switch platform {
        case .bilibili:
            if let bv = firstMatch(in: path, pattern: "(BV[0-9A-Za-z]{10})") { return bv }
            if let av = firstMatch(in: path, pattern: "av(\\d+)") { return "av" + av }
            if let bv = firstMatch(in: query, pattern: "bvid=(BV[0-9A-Za-z]{10})") { return bv }
            return nil
        case .xiaohongshu:
            // /explore/<24位>、/discovery/item/<24位>、短链 /a/<code>
            if let note = firstMatch(in: path, pattern: "/(?:explore|discovery/item)/([0-9a-f]{24})") { return note }
            if let note = firstMatch(in: path, pattern: "/(?:item|note)/([0-9a-f]{20,32})") { return note }
            return nil
        case .x:
            return firstMatch(in: path, pattern: "/status(?:es)?/(\\d+)")
        case .instagram:
            return firstMatch(in: path, pattern: "/(?:reel|reels|p|tv)/([A-Za-z0-9_-]{5,})")
        case .douyin:
            if let vid = firstMatch(in: path, pattern: "/(?:video|share/video|note)/(\\d{8,})") { return vid }
            if let modal = firstMatch(in: query, pattern: "(?:modal_id|vid)=(\\d{8,})") { return modal }
            return nil
        case .tiktok:
            if let vid = firstMatch(in: path, pattern: "/(?:video|photo)/(\\d{8,})") { return vid }
            return nil
        case .wechatChannels:
            return WeChatShare(url)?.contentID
        }
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        let captureIndex = match.numberOfRanges > 1 ? 1 : 0
        guard let captureRange = Range(match.range(at: captureIndex), in: text) else { return nil }
        return String(text[captureRange])
    }
}
